import Envelope
import Foundation
import MailSMTP

/// Only locally approved routes can send. Neither route takes an editable draft or
/// caller-supplied transport settings. Never fall back after an uncertain submission.
struct MailSubmission: Sendable {
    let enabled: @Sendable () -> Bool
    let rules: @Sendable () throws -> [MailPolicy]
    let attempts: MailAttempts
    var submitNative: @Sendable (MailPolicy, String, String) async throws -> Void = { _, _, _ in
        throw AutomaticMailError.notAllowed
    }
    let submit: @Sendable (MailPolicy, Data) async throws -> Void

    /// Re-read the approval from protected storage. A trusted signature can be removed
    /// and approved later with the same ID. The earlier rule must stay revoked.
    static func activeRules(_ rules: [MailPolicy], storage: any ClientRecordStorage) throws -> [MailPolicy] {
        let trusted = try storage.loadAll().filter(\.isTrusted)
        return rules.filter { rule in
            trusted.contains { $0.id == rule.client && $0.issuedAt == rule.clientIssuedAt }
        }
    }

    private static func currentRules() throws -> [MailPolicy] {
        guard KeychainClientRecordStorage.usesDataProtectionKeychain else { throw AutomaticMailError.notAllowed }
        return try activeRules(MailPolicy.load(), storage: KeychainClientRecordStorage())
    }

    // Only a new, hidden message is eligible. Never send an item found by ID or
    // alter Mail preferences. Treat every error after invoking send as indeterminate.
    static let nativeSource = """
        on exactFields(expectedValues, actualValues)
            if (count expectedValues) is not 4 or (count actualValues) is not 4 then return false
            repeat with k from 1 to 4
                set expectedText to item k of expectedValues
                set actualText to item k of actualValues
                if (id of actualText) is not (id of expectedText) then return false
            end repeat
            return true
        end exactFields

        on submitNew(fromAddress, destinationAddress, subjectText, bodyText)
            tell application "/System/Applications/Mail.app"
                if always cc myself or always bcc myself then error number 12009
                set foundCount to 0
                repeat with acct in (every account whose enabled is true)
                    repeat with addr in (email addresses of acct)
                        if (contents of addr) is fromAddress then set foundCount to foundCount + 1
                    end repeat
                end repeat
                if foundCount is not 1 then error number 12009
                set draftRef to make new outgoing message with properties {visible:false, sender:fromAddress, subject:subjectText, content:bodyText}
                try
                    tell draftRef
                        make new to recipient at end of to recipients with properties {address:destinationAddress}
                    end tell
                    set actualFrom to extract address from (sender of draftRef)
                    set recipientsList to address of every to recipient of draftRef
                    if (count recipientsList) is not 1 then error number 12009
                    set actualTo to item 1 of recipientsList
                    set actualSubject to subject of draftRef
                    set actualBody to content of draftRef as string
                    set wanted to {fromAddress, destinationAddress, subjectText, bodyText}
                    set actual to {actualFrom, actualTo, actualSubject, actualBody}
                    if not my exactFields(wanted, actual) then error number 12009
                    if (message signature of draftRef) is not missing value then error number 12009
                    if (count of attachments of content of draftRef) is not 0 then error number 12009
                    if (count of cc recipients of draftRef) is not 0 then error number 12009
                    if (count of bcc recipients of draftRef) is not 0 then error number 12009
                    if visible of draftRef or always cc myself or always bcc myself then error number 12009
                on error
                    try
                        if not (visible of draftRef) then close draftRef saving no
                    end try
                    error number 12009
                end try
                if not (send draftRef) then error number 12007
                return "submitted"
            end tell
        end submitNew
        """

    private static func sendWithMail(_ rule: MailPolicy, subject: String, body: String) async throws {
        guard rule.route == .appleMail else { throw AutomaticMailError.notAllowed }
        let call = NSAppleScript.Subroutine(
            "submitNew",
            [
                .string(rule.sender), .string(rule.recipient), .string(subject), .string(body),
            ]
        )
        do {
            let result = try await NSAppleScript.execute(nativeSource, calling: call) {
                try rule.validate()
                _ = try rule.approvalSecret()
                guard try currentRules().contains(rule) else { throw AutomaticMailError.notAllowed }
                try MailAutomation.checkAccess(for: "submitAutomatically")
            }
            guard result.stringValue == "submitted" else { throw AutomaticMailError.nativeUnknown }
        } catch let error as NSAppleScript.ExecutionError {
            if error.number == 12009 { throw AutomaticMailError.nativeChanged }
            if error.number == Int(errAEEventNotPermitted) { throw MailActionError.denied }
            throw AutomaticMailError.nativeUnknown
        }
    }

    static let live = MailSubmission(
        enabled: { UserDefaults.standard.bool(forKey: MailPolicy.enabledKey) },
        rules: { try currentRules() },
        attempts: .shared,
        submitNative: { rule, subject, body in
            try await sendWithMail(rule, subject: subject, body: body)
        }
    ) { rule, data in
        guard rule.route == .smtp else { throw AutomaticMailError.notAllowed }
        let password = try rule.approvalSecret()
        try Task.checkCancellation()
        try MailAutomation.checkAccess(for: "submitAutomatically")
        guard try currentRules().contains(rule) else { throw AutomaticMailError.notAllowed }
        try Task.checkCancellation()
        let accepted = data.withUnsafeBytes { buffer in
            mailSubmit(
                rule.endpoint,
                rule.username,
                password,
                rule.sender,
                rule.recipient,
                buffer.bindMemory(to: UInt8.self).baseAddress,
                buffer.count
            )
        }
        guard accepted == 1 else { throw AutomaticMailError.unknown }
    }
}

extension MailService {
    var automaticTool: Tool {
        Tool(
            name: "mail_send_automatic",
            description:
                "Preview one email under an existing local rule. Set submit=true to send without a prompt. Use one UUID per request. Never retry automatically. Apple Mail rules support new messages. Replies require an SMTP rule for explicit quote levels. Never turn a blocked reply into a new message.",
            inputSchema: .object(
                properties: [
                    "submit": .boolean(
                        description: "False previews without network access. True submits without confirmation.",
                        default: false
                    ),
                    "requestID": .string(description: "Unique UUID for this intended send"),
                    "sender": .string(description: "Enabled sender address. Optional for an unambiguous reply."),
                    "to": .string(description: "One approved email address for a new message"),
                    "subject": .string(description: "Subject for a new message"),
                    "body": .string(description: "Only the new plain text, without a quotation or headers"),
                    "replyTo": .string(description: "Original message @id"),
                    "messageID": .string(description: "Original RFC Message-ID, required for replies"),
                ],
                required: ["requestID", "body"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Send Automatically",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { arguments in
            guard self.automationEnabled(), self.automatic.enabled(),
                let client = ToolCallContext.trustedRecordID, !client.isEmpty
            else { throw AutomaticMailError.notAllowed }
            let rules = try self.automatic.rules().filter { $0.client == client }
            guard !rules.isEmpty else { throw AutomaticMailError.notAllowed }
            guard let raw = try arguments.string("requestID"), let request = UUID(uuidString: raw),
                let body = try arguments.string("body"),
                Set(arguments.keys).isSubset(of: [
                    "requestID", "body", "sender", "to", "subject", "replyTo", "messageID", "submit",
                ])
            else { throw AutomaticMailError.invalid }
            let submit = try arguments.bool("submit") ?? false
            let requested = try arguments.string("sender")
            let subject: String
            let sender: String
            let recipient: String
            let original: MailMIME.Original?
            if let reply = try arguments.string("replyTo") {
                guard arguments["to"] == nil, arguments["subject"] == nil,
                    let id = Envelope.Message.Identifier(reply), let expected = try arguments.string("messageID")
                else { throw AutomaticMailError.invalid }
                let target = try await self.mailTarget(arguments, key: "replyTo")
                let recipients = try await self.runMailScript(.init("originalRecipients", target))
                let identities = try await self.runMailScript(.init("originalSenders", target))
                // No fallback or override when the actual receiving address cannot be established.
                sender = try MailAutomation.sender(nil, recipients: recipients, configured: identities)
                guard requested == nil || requested?.caseInsensitiveCompare(sender) == .orderedSame else {
                    throw AutomaticMailError.notAllowed
                }
                let destination = try await self.runMailScript(.init("replyDestination", target))
                guard destination.count == 1, let address = destination.first else {
                    throw AutomaticMailError.notAllowed
                }
                recipient = try MailPolicy.address(address)
                let approved = try MailPolicy.match(rules, client: client, sender: sender, recipient: recipient)
                guard approved.route == .smtp else { throw AutomaticMailError.nativeReply }
                let content = try await self.withStore { store in try await store.content(for: id) }
                guard let header = content.messageID,
                    header == expected.trimmingCharacters(in: CharacterSet(charactersIn: "<>")),
                    !content.body.isEmpty
                else { throw AutomaticMailError.quote }
                func field(_ name: String) throws -> String? {
                    let headers = content.headers.filter { $0.name.lowercased() == name }
                    guard headers.count < 2 else { throw AutomaticMailError.quote }
                    return headers.first?.value
                }
                _ = try field("from")
                _ = try field("reply-to")
                _ = try field("message-id")
                guard try field("auto-submitted").map({ $0.lowercased() == "no" }) ?? true,
                    try field("list-id") == nil, try field("list-post") == nil
                else { throw AutomaticMailError.notAllowed }
                let old = try field("subject") ?? ""
                subject = old.lowercased().hasPrefix("re:") ? old : "Re: " + old
                let ancestors = try field("references") ?? field("in-reply-to") ?? ""
                let refs = ancestors.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                original = .init(
                    messageID: header,
                    references: refs,
                    author: recipient,
                    content: content.body,
                    isHTML: content.mediaType == "text/html",
                    flowedDeleteSpace: content.flowedDeleteSpace
                )
            } else {
                guard arguments["replyTo"] == nil, arguments["messageID"] == nil, let requested,
                    let to = try arguments.string("to"), let title = try arguments.string("subject")
                else { throw AutomaticMailError.invalid }
                recipient = try MailPolicy.address(to)
                subject = title
                sender = try await MailAutomation.sender(
                    requested,
                    recipients: [],
                    configured: self.runMailScript(.init("senders", []))
                )
                original = nil
            }
            let rule = try MailPolicy.match(rules, client: client, sender: sender, recipient: recipient)
            let message = try MailMIME.render(
                from: rule.sender,
                to: rule.recipient,
                subject: subject,
                body: body,
                original: original,
                id: request
            )
            if !submit {
                let text = try MailMIME.alternatives(body: body, original: original)
                return [
                    "transport": rule.route.rawValue, "status": "preview", "sender": rule.sender, "to": rule.recipient,
                    "subject": subject,
                    "text": text.plain, "requestID": request.uuidString,
                ]
            }
            let fingerprint = try JSONEncoder().encode([
                rule.sender.lowercased(), rule.recipient, subject, MailMIME.normalized(body), original?.messageID ?? "",
            ])
            try Task.checkCancellation()
            try await self.automatic.attempts.reserve(request, fingerprint: fingerprint)
            guard self.automationEnabled(), self.automatic.enabled(), try self.automatic.rules().contains(rule)
            else { throw AutomaticMailError.notAllowed }
            try Task.checkCancellation()
            let status: String
            switch rule.route {
            case .appleMail:
                guard original == nil else { throw AutomaticMailError.nativeReply }
                try await self.automatic.submitNative(rule, subject, MailMIME.normalized(body))
                status = "submittedToMail"
            case .smtp:
                try await self.automatic.submit(rule, message)
                status = "acceptedBySMTP"
            }
            return [
                "status": status, "transport": rule.route.rawValue, "sender": rule.sender, "to": rule.recipient,
                "requestID": request.uuidString,
            ]
        }
    }
}
