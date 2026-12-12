import CryptoKit
import Foundation

/// A snapshot read back from Mail. Only plain addresses and fields that fit in the
/// confirmation window without shortening or rewriting are eligible for delivery.
struct MailDraft: Sendable {
    let id: Int
    let connection: UUID
    let sender: String
    let digest: SHA256.Digest
    let expires: ContinuousClock.Instant

    init(id: Int, connection: UUID, sender: String, fields: [String], now: ContinuousClock.Instant = .now) throws {
        guard fields.count == 6, fields[0].caseInsensitiveCompare(sender) == .orderedSame,
            fields[0 ... 4].allSatisfy({ OutboundConfirmationRequest.sanitized($0, maxLength: 240) == $0 }),
            !fields[1].isEmpty, !fields[5].isEmpty, fields[5].utf8.count <= 256 * 1024,
            !fields[5].unicodeScalars.contains(where: {
                $0.properties.isBidiControl
                    || ($0.properties.generalCategory == .control && !"\t\r\n".unicodeScalars.contains($0))
            })
        else { throw DeliveryError.unavailable }
        for field in fields[0 ... 3] {
            guard try MailAutomation.addresses(field).joined(separator: ",") == field else {
                throw DeliveryError.unavailable
            }
        }
        self.id = id
        self.connection = connection
        self.sender = sender
        self.digest = try SHA256.hash(data: JSONEncoder().encode(fields))
        self.expires = now.advanced(by: .seconds(600))
    }

    func approval(for fields: [String]) throws -> OutboundConfirmationRequest {
        guard try SHA256.hash(data: JSONEncoder().encode(fields)) == digest else { throw DeliveryError.changed }
        let labels = ["From", "To", "Cc", "Bcc", "Subject"]
        return OutboundConfirmationRequest(
            action: "Send Email",
            clientName: ToolCallContext.clientName,
            details: labels.indices.map { .init(label: labels[$0], value: fields[$0], isIdentifier: $0 < 4) },
            body: fields[5]
        )
    }
}

/// Keep only a one-use capability, bound to this connection, and a digest.
actor MailDraftStore {
    private var entries: [UUID: MailDraft] = [:]

    func insert(_ draft: MailDraft) -> UUID {
        entries = entries.filter { $0.value.expires > .now }
        if entries.count >= 64, let oldest = entries.min(by: { $0.value.expires < $1.value.expires }) {
            entries.removeValue(forKey: oldest.key)
        }
        let token = UUID()
        entries[token] = draft
        return token
    }

    func take(_ token: UUID, connection: UUID, now: ContinuousClock.Instant = .now) throws -> MailDraft {
        guard let entry = entries[token], entry.connection == connection, entry.expires > now else {
            throw DeliveryError.unavailable
        }
        entries.removeValue(forKey: token)
        return entry
    }
}

enum DeliveryError: LocalizedError, CustomStringConvertible {
    case unavailable, changed, unknown

    var description: String {
        switch self {
        case .unavailable:
            return "Use a recent eligible draft from mail_compose on this connection, or review it in Mail."
        case .changed: return "The draft has changed. No email was sent. Review it in Mail."
        case .unknown:
            return
                "Mail did not confirm submission. Check Outbox and Sent before doing anything else. Do not retry automatically."
        }
    }

    var errorDescription: String? { description }
}

extension MailService {
    func sendTool(confirmer: any OutboundConfirming) -> Tool {
        Tool(
            name: "mail_send",
            description:
                "Ask the person to approve sending one unchanged Apple Mail draft. Never retry a submission automatically.",
            inputSchema: .object(
                properties: [
                    "draftID": .string(description: "One-use draftID from mail_compose, valid for 10 minutes")
                ],
                required: ["draftID"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Send Email",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { arguments in
            guard self.automationEnabled(), self.sendingEnabled(), arguments.count == 1,
                let token = try arguments.string("draftID").flatMap(UUID.init(uuidString:)),
                let connection = ToolCallContext.connectionID
            else { throw DeliveryError.unavailable }
            let draft = try await self.drafts.take(token, connection: connection)
            let identifier = NSAppleScript.Subroutine.Parameter.string(String(draft.id))
            let fields = try await self.runMailScript(.init("reviewDraft", [identifier]))
            let request = try draft.approval(for: fields)
            return try await confirmer.approve(request) {
                guard self.automationEnabled(), self.sendingEnabled(), draft.expires > .now else {
                    throw DeliveryError.unavailable
                }
                let configured = try await self.runMailScript(.init("senders", []))
                _ = try MailAutomation.sender(draft.sender, recipients: [], configured: configured)
                try Task.checkCancellation()
                let result = try await self.runMailScript(.init("deliverDraft", [identifier, .strings(fields)]))
                guard result == ["submitted"] else { throw DeliveryError.unknown }
                return ["status": "submittedToMail", "sender": draft.sender]
            }
        }
    }
}

extension MailAutomation {
    // Compare the entire envelope and body again inside the script, after confirmation.
    // Mail's send command reports submission, not delivery by the provider.
    static let deliverySource = """
        on joinedAddresses(addressesToJoin)
            set joined to ""
            repeat with addr in addressesToJoin
                if addr contains "," or addr is "" then error number 12006
                if joined is not "" then set joined to joined & ","
                set joined to joined & (contents of addr)
            end repeat
            return joined
        end joinedAddresses

        on draftForID(draftID)
            set localID to draftID as integer
            tell application "/System/Applications/Mail.app"
                set matches to every outgoing message whose id is localID
                if (count matches) is not 1 then error number 12006
                return item 1 of matches
            end tell
        end draftForID

        on fieldsOf(draftRef)
            tell application "/System/Applications/Mail.app"
                if not (visible of draftRef) then error number 12006
                if (count of attachments of content of draftRef) is not 0 then error number 12006
                set fromAddress to extract address from (sender of draftRef)
                set toLine to my joinedAddresses(address of every to recipient of draftRef)
                set ccLine to my joinedAddresses(address of every cc recipient of draftRef)
                set bccLine to my joinedAddresses(address of every bcc recipient of draftRef)
                return {fromAddress, toLine, ccLine, bccLine, subject of draftRef, content of draftRef as string}
            end tell
        end fieldsOf

        on reviewDraft(draftID)
            return my fieldsOf(my draftForID(draftID))
        end reviewDraft

        on deliverDraft(draftID, approvedFields)
            set draftRef to my draftForID(draftID)
            set currentFields to my fieldsOf(draftRef)
            considering case, diacriticals, punctuation, white space
                if currentFields is not approvedFields then error number 12006
            end considering
            tell application "/System/Applications/Mail.app"
                if not (send draftRef) then error number 12007
            end tell
            return {"submitted"}
        end deliverDraft
        """
}
