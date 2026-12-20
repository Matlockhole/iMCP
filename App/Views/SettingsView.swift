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
    func refreshToolLists() async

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

/// Group related settings for display only. Never infer identity from a reported name.
private struct ConnectionItem: Identifiable {
    let app: DoctorApp?
    let clients: [ClientRecord]
    var id: String { app.map { "app:" + $0.id } ?? "trust:" + (clients.first?.id ?? "") }

    var name: String {
        if let app { return app.rawValue }
        guard let client = clients.first else { return "Client" }
        if client.signature?.identifier == "com.anthropic.claude-code" { return "Claude Code" }
        return client.displayName
    }

    var symbol: String {
        switch app {
        case .claude: return "sun.max.fill"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .chatGPT: return "bubble.left.fill"
        case .cursor: return "cursorarrow"
        case .code: return "curlybraces"
        case .lmStudio: return "cpu.fill"
        case nil: return clients.first?.signature == nil ? "key.fill" : "terminal.fill"
        }
    }

    var tint: Color {
        switch app {
        case .claude: return Color(red: 0.88, green: 0.44, blue: 0.28)
        case .chatGPT: return .teal
        case .codex, .code: return .blue
        case .cursor, .lmStudio: return .purple
        case nil: return clients.first?.signature == nil ? .indigo : .gray
        }
    }

    @MainActor
    static func list(_ clients: [ClientRecord], doctor: ConnectionDoctor) -> [Self] {
        var apps = doctor.visibleApps
        for app in DoctorApp.allCases where !apps.contains(app) {
            if clients.contains(where: { $0.signature?.identifier == app.bundleID }) { apps.append(app) }
        }
        var remaining = clients
        var rows: [Self] = []
        for app in apps {
            let key = doctor.reports[app.sharedConfig]?.trustedID
            let matches = remaining.filter { client in
                if let signature = client.signature { return signature.identifier == app.bundleID }
                // A shared config cannot tell which of two installed apps used a key.
                return client.id == key && apps.filter { $0.sharedConfig == app.sharedConfig }.count == 1
            }
            rows.append(Self(app: app, clients: matches))
            remaining.removeAll { client in matches.contains { $0.id == client.id } }
        }
        return rows + remaining.map { Self(app: nil, clients: [$0]) }
    }
}

private struct ConnectionCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.10), lineWidth: 1))
    }
}

private struct ConnectionIcon: View {
    let item: ConnectionItem
    let url: URL?
    let size: CGFloat

    var body: some View {
        if let url {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable().frame(width: size, height: size)
        } else {
            Image(systemName: item.symbol)
                .font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(item.tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.23))
                .accessibilityHidden(true)
        }
    }
}

struct ClientsSettingsView<Model: SettingsModel>: View {
    @ObservedObject var model: Model
    @ObservedObject private var doctor: ConnectionDoctor
    @State private var showDoctor = false
    @State private var confirmingReset = false
    @State private var refresh = UUID()
    @State private var manual = false

    init(model: Model) {
        self.model = model
        self.doctor = model.connectionDoctor
    }

    private var rows: [ConnectionItem] {
        let items = ConnectionItem.list(model.trustedClients, doctor: doctor)
        let reports = doctor.reports
        var active: Set<String> = []
        for client in model.trustedClients where model.progress(for: client.id).contains(where: { $0.initialized }) {
            active.insert(client.id)
        }
        let connectedIDs = active
        return items.sorted { lhs, rhs in
            func rank(_ item: ConnectionItem) -> Int {
                if item.clients.contains(where: { connectedIDs.contains($0.id) }) { return 0 }
                if let app = item.app, let report = reports[app.sharedConfig],
                    report.state != .configured
                {
                    return 1
                }
                return item.clients.isEmpty ? 3 : 2
            }
            let left = rank(lhs)
            let right = rank(rhs)
            return left == right ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending : left < right
        }
    }

    private var needsReview: Bool {
        doctor.accessChecks.contains(where: \.needsAttention) || doctor.catalog?.isEmpty != false
            || model.sessions.values.contains { $0.health(comparedWith: doctor.catalog) == .stale }
    }

    private var summary: String {
        if doctor.lastCheck == nil { return "Checking server…" }
        if doctor.listener == .disabled { return "Server paused" }
        if doctor.listener != .listening || !doctor.executable { return "Server unavailable" }
        if needsReview {
            return "Review connection issues"
        }
        return "Server running"
    }

    private var header: some View {
        let online = doctor.listener == .listening && doctor.executable && !needsReview
        let active = model.sessions.values.filter { $0.initialized }.count
        let enabled = model.computedServiceConfigs.filter { $0.binding.wrappedValue }.count
        let sessions = active == 1 ? "1 active session" : "\(active) active sessions"
        return HStack(spacing: 12) {
            Image(systemName: online ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 26)).foregroundStyle(online ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(summary).font(.system(size: 16, weight: .semibold))
                Text("\(sessions) · \(enabled) services on").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showDoctor = true
                refresh = UUID()
            } label: {
                Label("Connection Doctor", systemImage: "stethoscope")
            }
        }
    }

    private var addMenu: some View {
        Menu {
            if doctor.selected[.claude] == nil {
                Button("Set Up Claude Desktop…") {
                    ClaudeDesktop.showConfigurationPanel()
                    refresh = UUID()
                }
                Divider()
            }
            Section("Select a configuration") {
                ForEach(DoctorApp.allCases) { app in
                    Button(app.rawValue + "…") {
                        doctor.select(app)
                        refresh = UUID()
                    }
                }
            }
            Divider()
            Button("Other MCP Client…") { manual = true }
        } label: {
            Label("Add App", systemImage: "plus")
        }
        .fixedSize()
        .disabled(doctor.writing)
    }

    var body: some View {
        let items = rows
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                ConnectionNotices(server: model, doctor: doctor)
                VStack(spacing: 8) {
                    HStack {
                        Text("Apps").font(.headline)
                        Spacer()
                        addMenu
                    }
                    ConnectionCard {
                        if items.isEmpty {
                            Text("Choose Add App to connect your first client.")
                                .foregroundStyle(.secondary).padding(14)
                        }
                        ForEach(items) { item in
                            if item.id != items.first?.id { Divider().padding(.leading, 56) }
                            ConnectionRow(item: item, server: model, doctor: doctor)
                        }
                    }
                }
                options
            }
            .padding(20)
        }
        .navigationTitle("Connections")
        .task(id: refresh) { await doctor.check(model) }
        .onChange(of: model.serverStatus) { refresh = UUID() }
        .onChange(of: model.trustedClients.map(\.id)) { refresh = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh = UUID()
        }
        .sheet(isPresented: $showDoctor) { DoctorSheet(server: model, doctor: doctor) }
        .alert("Remove All Trusted Clients?", isPresented: $confirmingReset) {
            Button("Remove All", role: .destructive) { model.resetTrustedClients() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var options: some View {
        ConnectionCard {
            VStack(alignment: .leading, spacing: 10) {
                DisclosureGroup("Manual setup and command line", isExpanded: $manual) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Use this command in your client, then reconnect.")
                        CopyLine(value: model.serverCommand)
                        Text("Codex and ChatGPT share a configuration. Register iMCP once.")
                        CopyLine(value: "codex mcp add iMCP -- " + shellPath)
                        Text("Claude Code")
                        CopyLine(value: "claude mcp add --scope user iMCP -- " + shellPath)
                    }.padding(.top, 8)
                }
                if !model.trustedClients.isEmpty || !model.legacyTrustedClientNames.isEmpty {
                    Divider()
                    DisclosureGroup("Manage trust") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(model.legacyTrustedClientNames, id: \.self) { name in
                                LabeledContent("Approve again: \(name)") {
                                    Button("Remove") { model.removeLegacyTrustedClient(name) }
                                }
                            }
                            Text(
                                "Removing trust closes its sessions. Other trusted entries can still authorize connections."
                            )
                            Button("Remove All Trust…", role: .destructive) { confirmingReset = true }
                        }.padding(.top, 8)
                    }
                }
            }
            .padding(12)
        }
    }

    private var shellPath: String {
        "'" + model.serverCommand.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

private struct ConnectionNotices<Model: SettingsModel>: View {
    @ObservedObject var server: Model
    @ObservedObject var doctor: ConnectionDoctor

    var body: some View {
        if let note = doctor.note {
            HStack {
                Text(note).font(.callout)
                Spacer()
                Button("Dismiss") { doctor.note = nil }.buttonStyle(.link)
            }
        }
        if server.hasPendingSetup {
            HStack {
                Text("Credential setup · \(server.waitingRequests) waiting")
                Spacer()
                Button("Continue Setup") { server.showPendingSetup() }
            }
        } else if server.waitingRequests > 0 {
            Text("Waiting for approval: \(server.waitingRequests)")
        }
        if server.recentRequests.count >= 3 {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                let count = server.recentRequests.filter { context.date.timeIntervalSince($0) < 30 }.count
                if count >= 3 {
                    Label("Repeated requests. Finish setup before retrying.", systemImage: "clock")
                        .foregroundStyle(.orange)
                }
            }
        }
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
        let icon =
            passed == nil ? "circle.dotted" : passed == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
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
    let catalog: Set<String>?

    var body: some View {
        if items.isEmpty {
            DoctorCheck(title: "Waiting for a connection", passed: nil)
        }
        ForEach(items.indices, id: \.self) { index in
            let item = items[index]
            if items.count > 1 { Text("Session \(index + 1)").font(.headline) }
            DoctorCheck(title: "Connection admitted", passed: true)
            DoctorCheck(
                title: item.initialized ? "MCP initialized" : "Waiting for MCP initialization",
                passed: item.initialized ? true : nil
            )
            switch item.health(comparedWith: catalog) {
            case .initializing: EmptyView()
            case .awaitingList: DoctorCheck(title: "Waiting for the first tool list request", passed: nil)
            case .stale: DoctorCheck(title: "The client’s last tool list is out of date", passed: false)
            case .empty: DoctorCheck(title: "The last tool list was empty", passed: false)
            case .listed(let count): DoctorCheck(title: "\(count) tools listed", passed: true)
            }
            if item.requestedRefresh {
                Text("Waiting for a new tool list request. If this persists, reconnect in the app.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct ConnectionRow<Model: SettingsModel>: View {
    let item: ConnectionItem
    @ObservedObject var server: Model
    @ObservedObject var doctor: ConnectionDoctor
    var diagnostic = false
    @State private var expanded = false
    @State private var removing: ClientRecord?

    private var report: ConnectionRepair.Report? {
        guard let app = item.app else { return nil }
        return doctor.reports[app.sharedConfig]
    }

    private var sessions: [SessionProgress] {
        item.clients.flatMap { server.progress(for: $0.id) }
    }

    private var connected: Bool { sessions.contains { $0.initialized } }
    private var pending: Bool { item.clients.contains { server.awaitingCredential.contains($0.id) } }
    private var subtitle: String {
        switch report?.state {
        case .wrongPath: return "Server path changed"
        case .missing: return "iMCP is missing from settings"
        case .unknownKey: return "Unrecognized credential"
        case .unsupported: return "Check configuration format"
        default: break
        }
        if pending { return "Waiting for first key use" }
        if let app = item.app, report == nil, doctor.selected[app.sharedConfig] != nil {
            return "Settings unavailable"
        }
        if diagnostic && report != nil {
            return report?.trustedID == nil ? "Server path matches" : "Path and key match"
        }
        if item.clients.count > 1 { return "\(item.clients.count) trusted entries" }
        if let client = item.clients.first {
            if let signature = client.signature { return signature.publisher ?? "Verified signature" }
            return "Credential · reported name"
        }
        return report == nil ? "Select settings to check" : "Server path matches"
    }

    private var issue: Bool {
        if let report { return report.state != .configured }
        guard let app = item.app else { return false }
        return doctor.selected[app.sharedConfig] != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 10) {
                        ConnectionIcon(
                            item: item,
                            url: item.app.flatMap { doctor.installed[$0] },
                            size: diagnostic ? 28 : 34
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).fontWeight(.semibold).lineLimit(1)
                            Text(subtitle).font(.callout)
                                .foregroundStyle(issue || pending ? Color.orange : Color.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Show or hide details")
                action
                Button {
                    expanded.toggle()
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 14, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Hide details" : "Show details")
            }
            if expanded {
                Divider()
                ForEach(item.clients) { client in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(client.displayName).font(.callout.monospaced()).textSelection(.enabled)
                        if let signature = client.signature {
                            Text("Verified signature · Team \(signature.team)")
                        }
                        Text("Trusted since \(client.issuedAt.formatted())")
                        if let date = server.lastAuthentication[client.id] {
                            Text("Last automatic approval: \(date.formatted())")
                        }
                        SessionChecks(items: server.progress(for: client.id), catalog: doctor.catalog)
                        Button("Remove Trust…", role: .destructive) { removing = client }
                    }.font(.callout)
                }
                if let app = item.app {
                    AppSettingsDetails(app: app, server: server, doctor: doctor)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, diagnostic ? 8 : 10)
        .alert(
            "Remove Trust?",
            isPresented: Binding(
                get: { removing != nil },
                set: { if !$0 { removing = nil } }
            ),
            presenting: removing
        ) { client in
            Button("Remove", role: .destructive) { server.removeTrustedClient(client) }
            Button("Cancel", role: .cancel) {}
        } message: { client in
            Text("Sessions authorized by \(client.displayName) will close.")
        }
    }

    @ViewBuilder private var action: some View {
        if let app = item.app, report?.state == .wrongPath || report?.state == .missing {
            Button(report?.state == .wrongPath ? "Fix Path" : "Add iMCP") {
                Task { await doctor.change(app, server: server, undo: false) }
            }
            .buttonStyle(.borderedProminent)
            .help(
                "Update the iMCP command in \(doctor.selected[app.sharedConfig]?.path ?? app.relativePath). Undo is available in this session."
            )
            .disabled(doctor.writing || doctor.checking || !doctor.executable)
        } else if let app = item.app, let backup = doctor.backups[app.sharedConfig],
            backup.url == doctor.selected[app.sharedConfig], backup.revision == report?.revision
        {
            Button("Undo Repair") {
                Task { await doctor.change(app, server: server, undo: true) }
            }.disabled(doctor.writing || doctor.checking)
        } else if issue {
            Button("Review") { expanded = true }
        } else if pending && server.hasPendingSetup {
            Button("Finish Setup") { server.showPendingSetup() }
        } else if let app = item.app, report == nil, diagnostic || item.clients.isEmpty {
            Button("Choose File…") {
                doctor.select(app)
                Task { await doctor.check(server) }
            }.disabled(doctor.writing)
        } else if diagnostic {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Passed")
        } else {
            let state =
                pending
                ? "Awaiting key"
                : connected
                    ? "Connected" : !sessions.isEmpty ? "Starting" : item.clients.isEmpty ? "Configured" : "Idle"
            let tint: Color = pending ? .orange : connected ? .green : .secondary
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(state).font(.caption.weight(.medium))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(tint.opacity(0.10), in: Capsule())
        }
    }
}

private struct AppSettingsDetails<Model: SettingsModel>: View {
    let app: DoctorApp
    @ObservedObject var server: Model
    @ObservedObject var doctor: ConnectionDoctor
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
        VStack(alignment: .leading, spacing: 7) {
            DoctorCheck(
                title: doctor.installed[app] == nil ? "App not detected" : "App detected",
                passed: doctor.installed[app] == nil ? nil : true
            )
            Text(doctor.selected[key]?.path ?? "~/" + app.relativePath)
                .textSelection(.enabled).font(.caption.monospaced()).foregroundStyle(.secondary)
            if let report {
                DoctorCheck(title: status, passed: report.state == .configured)
                if let id = report.trustedID {
                    Text("Sessions using this key").font(.headline)
                    SessionChecks(items: server.progress(for: id), catalog: doctor.catalog)
                } else if report.state == .unknownKey {
                    Text(
                        "Review IMCP_CLIENT_CREDENTIAL in the client. A signature can also authorize it. Reconnect for a new approval if needed."
                    )
                    if report.removableKey {
                        Button("Reset Unknown Key…") { confirmReset = true }
                            .disabled(doctor.checking || doctor.writing)
                            .alert("Remove the unrecognized iMCP key?", isPresented: $confirmReset) {
                                Button("Remove Key", role: .destructive) {
                                    Task { await doctor.change(app, server: server, undo: false, resetKey: true) }
                                }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text(
                                    "This removes only IMCP_CLIENT_CREDENTIAL in the selected file. Reconnect for approval. Undo is available until iMCP quits if the file stays unchanged."
                                )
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
                Text(
                    "Only the iMCP server command will be set. JSON formatting may change. Undo is available until iMCP quits, unless the file changes again."
                )
            }
            Button(doctor.selected[key] == nil ? "Choose Settings…" : "Change File…") {
                doctor.select(app)
                Task { await doctor.check(server) }
            }.disabled(doctor.writing || doctor.checking)
        }.font(.callout)
    }
}

struct DoctorSheet<Model: SettingsModel>: View {
    @ObservedObject var server: Model
    @ObservedObject var doctor: ConnectionDoctor
    @Environment(\.dismiss) private var dismiss

    @AppStorage("settingsPane") private var pane = SettingsPane.general
    @State private var showPassed = false

    @ViewBuilder private func accessRow(_ item: ServiceAccessCheck) -> some View {
        HStack {
            switch item.status {
            case .granted:
                DoctorCheck(title: "\(item.name) access granted", passed: true)
            case .foldersSaved:
                DoctorCheck(title: "Files has saved folders. Access not tested.", passed: nil)
            case .restricted:
                DoctorCheck(title: "\(item.name) access restricted by macOS", passed: false)
            case .notRequested:
                DoctorCheck(title: "\(item.name) needs permission", passed: false)
                Spacer()
                Button("Request Access…") { Task { await doctor.requestAccess(item, on: server) } }
            case .insufficient:
                DoctorCheck(title: "\(item.name) needs full access", passed: false)
                Spacer()
                Button("Privacy Settings…") {
                    guard server is ServerController, let section = item.privacyPane else { return }
                    let link =
                        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_\(section)"
                    if let url = URL(string: link), NSWorkspace.shared.open(url) { return }
                    doctor.note = "Open System Settings → Privacy & Security → \(section) to review iMCP access."
                }
                .help("Review iMCP in System Settings → Privacy & Security → \(item.privacyPane ?? item.name)")
            case .noFolders, .unreadable:
                DoctorCheck(
                    title: item.status == .noFolders
                        ? "Files has no shared folders" : "Files can’t read the saved folder list",
                    passed: false
                )
                Spacer()
                Button("Review Files…") {
                    guard server is ServerController else { return }
                    dismiss()
                    pane = .service(item.id)
                }
            }
        }
        .disabled(doctor.writing || doctor.checking)
    }

    private var access: some View {
        let issues = doctor.accessChecks.filter(\.needsAttention)
        let others = doctor.accessChecks.filter { !$0.needsAttention }
        return VStack(alignment: .leading, spacing: 7) {
            Text("Service access").font(.headline)
            ConnectionCard {
                VStack(alignment: .leading, spacing: 9) {
                    if doctor.accessChecks.isEmpty {
                        Text("Enable Calendar, Contacts, Files, Photos or Reminders to check access.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(issues) { item in accessRow(item) }
                    if !others.isEmpty {
                        DisclosureGroup("Checked services (\(others.count))", isExpanded: $showPassed) {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(others) { item in accessRow(item) }
                            }
                            .padding(.top, 6)
                        }
                    }
                }
                .padding(12)
            }
        }
    }

    private var listenerLabel: String {
        switch doctor.listener {
        case .disabled: return "Enable the server in the menu bar"
        case .stopped: return "Server stopped"
        case .unavailable: return "Socket unavailable. Check for another copy of iMCP."
        case .listening: return "Listening on the local socket"
        case nil: return "Checking the socket…"
        }
    }

    private var apps: [ConnectionItem] {
        let items = ConnectionItem.list(server.trustedClients, doctor: doctor)
            .filter { item in item.app.map { doctor.visibleApps.contains($0) } ?? false }
        let reports = doctor.reports
        return items.sorted { lhs, rhs in
            func score(_ item: ConnectionItem) -> Int {
                guard let app = item.app, let report = reports[app.sharedConfig] else { return 1 }
                return report.state == .configured ? 2 : 0
            }
            return score(lhs) < score(rhs)
        }
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 9) {
            DoctorCheck(
                title: doctor.executable ? "Server executable available" : "Server executable unavailable",
                passed: doctor.lastCheck == nil ? nil : doctor.executable
            )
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
            Divider()
            if doctor.catalog?.isEmpty == true {
                DoctorCheck(title: "No tools enabled. Turn on a service and its tools in Settings.", passed: false)
            } else if doctor.catalog == nil && doctor.listener == .listening {
                DoctorCheck(title: "Couldn’t load the available tool list", passed: false)
            }
            let sessions = server.sessions.sorted { $0.key.uuidString < $1.key.uuidString }.map(\.value)
            SessionChecks(items: sessions, catalog: doctor.catalog)
            if sessions.contains(where: { $0.canRefresh(comparedWith: doctor.catalog) }) {
                HStack {
                    Text("Ask affected apps to reload available tools.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh Tools") {
                        Task {
                            await server.refreshToolLists()
                            await doctor.check(server)
                        }
                    }
                    .disabled(doctor.checking || doctor.writing)
                }
            }
            if let date = server.lastUnknownCredential {
                Text("Last unrecognized credential: \(date.formatted())").foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 11) {
                Image(systemName: "stethoscope")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connection Doctor").font(.title3.bold())
                    if let date = doctor.lastCheck {
                        Text("Checked \(date.formatted(date: .omitted, time: .shortened))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if doctor.checking || doctor.writing {
                    ProgressView().controlSize(.small)
                }
                Button("Run Checks") { Task { await doctor.check(server) } }
                    .disabled(doctor.checking || doctor.writing)
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ConnectionNotices(server: server, doctor: doctor)
                    VStack(alignment: .leading, spacing: 7) {
                        Text("App settings").font(.headline)
                        let items = apps
                        ConnectionCard {
                            if items.isEmpty {
                                Text("Choose Add App in Connections to select a configuration.").padding(12)
                            }
                            ForEach(items) { item in
                                if item.id != items.first?.id { Divider().padding(.leading, 50) }
                                ConnectionRow(item: item, server: server, doctor: doctor, diagnostic: true)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Server and sessions").font(.headline)
                        ConnectionCard { checks }
                    }
                    access
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
            }
            Divider()
            HStack {
                Text("Run Checks is read-only.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(width: 484, height: 570)
    }
}
