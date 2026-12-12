import SwiftUI

/// Only a person at the Mac can create an unattended submission rule.
struct MailRulesView: View {
    let clients: [ClientRecord]
    @Binding var enabled: Bool
    @State private var rules: [MailPolicy] = []
    @State private var adding = false
    @State private var failure: String?

    var body: some View {
        Section {
            Toggle("Allow automatic delivery", isOn: $enabled)
                .disabled(rules.isEmpty && !enabled)
            ForEach(rules) { rule in
                HStack {
                    VStack(alignment: .leading) {
                        Text("\(rule.sender) → \(rule.recipient)")
                        Text(
                            "\(clients.first { $0.id == rule.client && $0.issuedAt == rule.clientIssuedAt }?.displayName ?? "Unavailable client") · \(rule.route == .appleMail ? "Apple Mail" : rule.host)"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove", role: .destructive) {
                        do {
                            try rule.removeApproval()
                            try save(rules.filter { $0.id != rule.id })
                            if rules.isEmpty { enabled = false }
                        } catch { failure = error.localizedDescription }
                    }
                }
            }
            Button("Add Delivery Rule…") { adding = true }
                .disabled(clients.isEmpty || !KeychainClientRecordStorage.usesDataProtectionKeychain)
            if !KeychainClientRecordStorage.usesDataProtectionKeychain {
                Text("Automatic delivery requires a signed build with access to the data protection keychain.")
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        } header: {
            Text("Unattended Sending")
        } footer: {
            Text(
                "Each rule lets one trusted client send arbitrary text without asking, including quoted mail, to one exact address. Only grant this to clients and recipients you trust. Maximum 2 attempts per minute and 10 per day. Reconnect after trusting a new client."
            )
        }
        .onAppear {
            do { rules = try MailPolicy.load() } catch { failure = error.localizedDescription }
        }
        .sheet(isPresented: $adding) {
            MailRuleEditor(clients: clients) { rule, password in
                guard
                    !rules.contains(where: {
                        $0.client == rule.client && $0.sender.caseInsensitiveCompare(rule.sender) == .orderedSame
                            && $0.recipient == rule.recipient
                    })
                else { throw AutomaticMailError.invalid }
                try rule.storeApproval(password)
                do { try save(rules + [rule]) } catch {
                    try? rule.removeApproval()
                    throw error
                }
            }
        }
    }

    private func save(_ values: [MailPolicy]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(values), forKey: MailPolicy.rulesKey)
        rules = values
    }
}

private struct MailRuleEditor: View {
    let clients: [ClientRecord]
    let add: (MailPolicy, String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var client = ""
    @State private var sender = ""
    @State private var recipient = ""
    @State private var route = MailPolicy.Transport.appleMail
    @State private var host = ""
    @State private var port = 587
    @State private var username = ""
    @State private var password = ""
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Automatic Delivery Rule").font(.headline)
            Form {
                Picker("Trusted client", selection: $client) {
                    Text("Choose a client").tag("")
                    ForEach(clients) { record in
                        Text("\(record.displayName) · \(record.signature?.team ?? String(record.id.prefix(12)))").tag(
                            record.id
                        )
                    }
                }
                TextField("From address in Mail", text: $sender)
                TextField("Allowed recipient", text: $recipient)
                Picker("Delivery", selection: $route) {
                    Text("Apple Mail · new messages").tag(MailPolicy.Transport.appleMail)
                    Text("SMTP · new messages and replies").tag(MailPolicy.Transport.smtp)
                }
                if route == .smtp {
                    TextField("SMTP hostname", text: $host)
                    Picker("Transport", selection: $port) {
                        Text("587 · Require STARTTLS").tag(587)
                        Text("465 · TLS").tag(465)
                    }
                    TextField("SMTP username", text: $username)
                    SecureField("App password", text: $password)
                }
            }
            Text(
                route == .appleMail
                    ? "Uses Mail’s signed-in account. No extra password. Automatic replies require SMTP to preserve quote levels. Automatic Cc/Bcc and signatures can prevent sending."
                    : "Use an authorized SMTP login. The password stays in Keychain. Messages bypass Mail’s Outbox. This rule allows automatic replies including quoted history."
            )
            .font(.callout)
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Rule") {
                    guard let record = clients.first(where: { $0.id == client && $0.isTrusted }) else {
                        failure = AutomaticMailError.notAllowed.localizedDescription
                        return
                    }
                    let rule = MailPolicy(
                        id: UUID(),
                        client: client,
                        clientIssuedAt: record.issuedAt,
                        sender: sender,
                        recipient: recipient,
                        host: route == .appleMail ? "" : host,
                        port: route == .appleMail ? 0 : port,
                        username: route == .appleMail ? "" : username,
                        transport: route
                    )
                    do {
                        try add(rule, password)
                        password = ""
                        dismiss()
                    } catch { failure = error.localizedDescription }
                }
                .disabled(client.isEmpty || (route == .smtp && password.isEmpty))
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}
