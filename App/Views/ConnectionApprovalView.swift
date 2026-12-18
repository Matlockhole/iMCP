import AppKit
import OSLog
import SwiftUI
import UserNotifications

struct ConnectionApprovalView: View {
    let request: ClientCredentialStore.Request
    let enabledServiceNames: [String]
    let onApprove: (Bool) -> Void  // Bool parameter is for "always allow"
    let onDeny: () -> Void

    /// How long "Allow" stays off after the dialog appears.
    ///
    /// The panel can appear under a click meant for another window.
    static let allowDelay: Duration = .seconds(1)

    @State private var alwaysAllow = false
    @State private var canAllow = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AppIcon(isUnverified: request.verifiedClient == nil)

            VStack(alignment: .leading, spacing: 4) {
                Text(request.title)
                    .font(.title2)
                    .fontWeight(.semibold)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                if let client = request.verifiedClient, let publisher = request.verifiedPublisher,
                    let accessibilityLabel = request.verifiedPublisherAccessibilityLabel
                {
                    Label {
                        Text(publisher)
                    } icon: {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    }
                    .help("Team \(client.signature.team)")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilityLabel)
                    .accessibilityValue("Team \(client.signature.team)")
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(notes, id: \.self) { note in
                    Text(note)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Toggle(request.alwaysAllowLabel, isOn: $alwaysAllow)
                    .toggleStyle(.checkbox)
                if let note = request.alwaysAllowNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                }
            }

            // Neither button is the default, so that Return doesn't answer the dialog.
            HStack(spacing: 12) {
                Spacer()
                Button("Don’t Allow") {
                    onDeny()
                }
                .keyboardShortcut(.cancelAction)

                Button("Allow") {
                    onApprove(alwaysAllow)
                }
                .disabled(!canAllow)
            }
        }
        .task {
            guard (try? await Task.sleep(for: Self.allowDelay)) != nil else { return }
            canAllow = true
        }
        .padding(20)
        .frame(width: 400, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(NSColor.windowBackgroundColor))
    }

    /// The lines between the title and the checkbox.
    private var notes: [String] {
        [
            request.identityNote,
            ClientCredentialStore.Request.servicesNote(for: enabledServiceNames),
            request.sharedAccessNote,
            request.legacyNameNote,
        ].compactMap { $0 }
    }
}

/// iMCP's icon, with a caution badge for a client that iMCP couldn't verify.
private struct AppIcon: View {
    let isUnverified: Bool

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .frame(width: 64, height: 64)
            .overlay(alignment: .bottomTrailing) {
                if isUnverified {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .yellow)
                        .font(.system(size: 24))
                        .offset(x: 4, y: 4)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isUnverified ? "Caution: unverified app" : "iMCP")
    }
}

/// A nonactivating panel normally takes focus only if the clicked view needs keyboard input.
private final class ConnectionApprovalPanel: NSPanel {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, !isKeyWindow {
            makeKey()
        }
        super.sendEvent(event)
    }
}

@MainActor
class ConnectionApprovalWindowController: NSObject, NSWindowDelegate {
    private var notificationID: String?
    /// Open approval windows, keyed by approval key.
    /// Several clients can ask for approval at once,
    /// so each one gets its own window and its own close path.
    private var windows: [String: NSWindow] = [:]
    /// Deny handlers for windows the user closes with the title bar button
    /// instead of answering. Removed once a window has been answered.
    private var denyHandlers: [String: () -> Void] = [:]

    func showApprovalWindow(
        id: String,
        request: ClientCredentialStore.Request,
        enabledServiceNames: [String],
        onApprove: @escaping (Bool) -> Void,
        onDeny: @escaping () -> Void
    ) {
        // Replace any stale window for the same key.
        closeWindow(for: id)

        // Create the SwiftUI view
        let approvalView = ConnectionApprovalView(
            request: request,
            enabledServiceNames: enabledServiceNames,
            onApprove: { [weak self] alwaysTrust in
                self?.closeWindow(for: id)
                onApprove(alwaysTrust)
            },
            onDeny: { [weak self] in
                self?.closeWindow(for: id)
                onDeny()
            }
        )

        let window = Self.makeWindow(for: approvalView)
        window.delegate = self

        // Initial centering
        window.center()

        // Store references
        let cascadeIndex = windows.count
        windows[id] = window
        denyHandlers[id] = onDeny

        // Leave keyboard focus with the current app until the person clicks the panel.
        window.orderFrontRegardless()
        notifyAboutPendingApproval()

        // Center again after showing to ensure proper positioning.
        // Offset each additional window so concurrent requests
        // do not hide each other.
        Task { @MainActor in
            if let screen = NSScreen.main {
                let screenRect = screen.visibleFrame
                let windowRect = window.frame
                let offset = CGFloat(cascadeIndex) * 24
                let x = (screenRect.width - windowRect.width) / 2 + screenRect.origin.x + offset
                let y = (screenRect.height - windowRect.height) / 2 + screenRect.origin.y - offset
                window.setFrameOrigin(NSPoint(x: x, y: y))
            }
        }
    }

    /// Makes the window for an approval dialog, which ``ScreenshotMode`` also captures.
    static func makeWindow(for approvalView: ConnectionApprovalView) -> NSWindow {
        let hostingController = NSHostingController(rootView: approvalView)

        // Size the window to fit the view, which grows with its notes.
        let window = ConnectionApprovalPanel(
            contentRect: NSRect(origin: .zero, size: hostingController.view.fittingSize),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        window.title = "Connection Request"
        window.contentViewController = hostingController
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.hidesOnDeactivate = false
        window.isMovableByWindowBackground = false
        window.titlebarAppearsTransparent = false
        return window
    }

    /// Send one notification while requests are pending, only with prior permission.
    private func notifyAboutPendingApproval() {
        guard notificationID == nil else { return }
        let id = "connection-approval-\(UUID().uuidString)"
        notificationID = id
        Task {
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .authorized,
                notificationID == id
            else { return }

            let content = UNMutableNotificationContent()
            content.title = "Connection Request"
            content.body = "An app wants to connect to iMCP."
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            do {
                try await center.add(request)
                // The last panel may have closed while the notification was being scheduled.
                if notificationID != id { removeNotification(id) }
            } catch {
                Logger.server.error("Failed to send approval notification: \(error.localizedDescription)")
            }
        }
    }

    private func removeNotification(_ id: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    func closeWindow(for id: String) {
        denyHandlers.removeValue(forKey: id)
        windows[id]?.close()
    }

    /// Treat closing a window with the title bar button as a denial,
    /// so the waiting connection is released instead of hanging forever.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
            let id = windows.first(where: { $0.value === window })?.key
        else { return }

        windows.removeValue(forKey: id)
        window.delegate = nil
        denyHandlers.removeValue(forKey: id)?()
        if windows.isEmpty, let notificationID {
            removeNotification(notificationID)
            self.notificationID = nil
        }
    }
}

#if DEBUG
    #Preview("Verified tool") {
        ConnectionApprovalView(
            request: Fixtures.verifiedToolRequest,
            enabledServiceNames: ["Calendar", "Contacts", "Reminders"],
            onApprove: { _ in },
            onDeny: {}
        )
    }

    #Preview("Verified app") {
        ConnectionApprovalView(
            request: Fixtures.verifiedAppRequest,
            enabledServiceNames: ["Calendar", "Contacts", "Reminders"],
            onApprove: { _ in },
            onDeny: {}
        )
    }

    #Preview("Verified app, no organization") {
        ConnectionApprovalView(
            request: Fixtures.verifiedAppWithoutOrganizationRequest,
            enabledServiceNames: [],
            onApprove: { _ in },
            onDeny: {}
        )
    }

    #Preview("Unverified") {
        ConnectionApprovalView(
            request: Fixtures.unverifiedRequest,
            enabledServiceNames: ["Calendar", "Contacts", "Reminders"],
            onApprove: { _ in },
            onDeny: {}
        )
    }

    #Preview("Known credential") {
        ConnectionApprovalView(
            request: Fixtures.knownCredentialRequest,
            enabledServiceNames: ["Calendar"],
            onApprove: { _ in },
            onDeny: {}
        )
    }

    #Preview("Unknown credential") {
        ConnectionApprovalView(
            request: Fixtures.unknownCredentialRequest,
            enabledServiceNames: ["Calendar", "Contacts"],
            onApprove: { _ in },
            onDeny: {}
        )
    }
#endif

/// Keep the credential in this window only, until closed or verified by a new connection.
@MainActor
final class CredentialSetupWindow: NSObject, NSWindowDelegate, ObservableObject {
    let recordID: String
    let clientName: String
    private var credential: String?
    private var window: NSWindow?
    private let onClose: () -> Void
    @Published private(set) var copied = false
    @Published private(set) var verified = false

    init(credential: String, recordID: String, clientName: String, onClose: @escaping () -> Void) {
        self.credential = credential
        self.recordID = recordID
        self.clientName = clientName
        self.onClose = onClose
    }

    func show() {
        let view = CredentialSetupView(setup: self)
        let panel = NSWindow(contentViewController: NSHostingController(rootView: view))
        panel.styleMask = [.titled, .closable]
        panel.title = "Connect a Client"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        window = panel
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func showExisting() {
        window?.makeKeyAndOrderFront(nil)
    }

    func copyValue() {
        guard let credential else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        copied = pasteboard.setString(credential, forType: .string)
    }

    func confirm() {
        credential = nil
        verified = true
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        credential = nil
        window?.delegate = nil
        window = nil
        onClose()
    }
}

private struct CredentialSetupView: View {
    @ObservedObject var setup: CredentialSetupWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(setup.clientName).font(.title2.bold())
            if setup.verified {
                Label("Credential verified", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("A new connection used this credential successfully.")
            } else {
                Text("Add this environment variable to the iMCP server in your client’s settings.")
                Text(ClientCredential.environmentVariable)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                Button(setup.copied ? "Copy Value Again" : "Copy Value") {
                    setup.copyValue()
                }
                Text("Save and reconnect the client. Keep this window open until the credential is verified.")
                Label("Waiting for the credential…", systemImage: "clock")
                    .foregroundStyle(.secondary)
                Text("Once this window closes, iMCP can’t show the value again. Closing keeps the approval.")
                    .font(.caption)
            }
            Divider()
            HStack {
                Text("Other requests wait until you close this window and may time out.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(setup.verified ? "Done" : "Close") { setup.close() }
            }
        }
        .padding(22)
        .frame(width: 420, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
