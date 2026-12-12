import Foundation
import Envelope
import SQLite3
import AppKit
import XCTest

final class MailTests: XCTestCase {
    func testPackageErrorsPreserveToolGuidance() throws {
        XCTAssertThrowsError(try MailService.shared.mailboxID(from: "INBOX")) { error in
            let description = String(describing: MailToolError(underlying: error))
            XCTAssertTrue(description.contains("@id"))
            XCTAssertTrue(description.contains("\"V10:12\""))
            XCTAssertTrue(description.contains("url field"))
        }
        XCTAssertEqual(try MailService.shared.mailboxID(from: "V10:12").description, "V10:12")
        XCTAssertThrowsError(try MailService.shared.mailboxID(from: "12"))
        XCTAssertEqual(
            String(
                describing: MailToolError(underlying: Envelope.Message.FetchRequest.ValidationError.limitOutOfRange)
            ),
            "Invalid argument: limit must be 1 through 100"
        )
        XCTAssertTrue(MailToolError(underlying: Envelope.MailError.databaseBusy).localizedDescription.contains("iMCP"))
    }

    func testSearchPageValueWithoutCount() {
        let value = Envelope.Store.SearchResult.pageValue(records: [], nextCursor: nil, indexedMessageCount: nil)
        let localIndex = value.objectValue?["localIndex"]?.objectValue
        XCTAssertEqual(localIndex?["indexedMessageCount"], .null)
        XCTAssertEqual(localIndex?["syncStatus"], "unknown")
        XCTAssertTrue(localIndex?["description"]?.stringValue?.contains("could not be counted") ?? false)
        XCTAssertEqual(value.objectValue?["itemListElement"], .array([]))
        XCTAssertEqual(value.objectValue?["nextCursor"], .null)
    }

    func testSearchPageValueWithCount() {
        let value = Envelope.Store.SearchResult.pageValue(records: [], nextCursor: nil, indexedMessageCount: 42)
        let localIndex = value.objectValue?["localIndex"]?.objectValue
        XCTAssertEqual(localIndex?["indexedMessageCount"], .int(42))
        XCTAssertTrue(localIndex?["description"]?.stringValue?.contains("before search filters") ?? false)
    }

    func testCompositionEncodingAndFailure() throws {
        let composition = MailComposition(
            to: "a@example.com,b@example.com",
            cc: "c@example.com",
            bcc: "d@example.com",
            subject: "A & B?#% café",
            body: "one\ntwo &+?#%"
        )
        let url = try composition.url
        XCTAssertTrue(url.absoluteString.hasPrefix("mailto:a%40example.com,b%40example.com?cc=c%40example.com&bcc="))
        XCTAssertTrue(url.absoluteString.contains("subject=A%20%26%20B%3F%23%25%20caf%C3%A9"))
        XCTAssertTrue(url.absoluteString.contains("body=one%0D%0Atwo%20%26%2B%3F%23%25"))
        XCTAssertThrowsError(try MailComposition(to: "a@example.com\r\nBcc: x@example.com").url)
        XCTAssertThrowsError(try MailComposition(subject: "Hi\nBcc: x").url)
        XCTAssertThrowsError(try composition.open(using: { _ in false })) { error in
            XCTAssertEqual(error as? MailError, .composeFailed)
            XCTAssertEqual(
                String(describing: error),
                "The default email app could not open the compose URL."
            )
        }
        var opened: URL?
        try composition.open {
            opened = $0; return true
        }
        XCTAssertEqual(opened, url)
        XCTAssertEqual(try MailComposition().url.absoluteString, "mailto:")
    }
}

/// Tests that run the Mail tools against a synthetic Mail folder.
final class MailIndexTests: XCTestCase {
    private var fixture: MailFixture!
    private var service: MailService!

    override func setUpWithError() throws {
        fixture = try MailFixture()
        service = MailService(mailDirectoryURL: fixture.root)
    }

    override func tearDown() {
        service = nil
        fixture = nil
    }

    func testMailboxesListReadsTheIndexAndAccountMap() async throws {
        let result = try await call("mail_mailboxes_list")
        let mailboxes = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue)
        XCTAssertEqual(mailboxes.compactMap { $0.objectValue?["@id"]?.stringValue }, ["V10:2", "V10:1"])
        XCTAssertEqual(mailboxes.compactMap { $0.objectValue?["name"]?.stringValue }, ["Archive", "INBOX"])
        let account = try XCTUnwrap(mailboxes.first?.objectValue?["account"]?.objectValue)
        XCTAssertEqual(account["@id"], .string(MailFixture.accountID))
        XCTAssertEqual(account["email"], "alice@example.com")
    }

    func testSearchReturnsNewestFirstWithUnixEpochDates() async throws {
        let result = try await call("mail_messages_search")
        XCTAssertEqual(rowIDs(result), [3, 2, 1, 4])
        XCTAssertEqual(result.objectValue?["nextCursor"], .null)
        XCTAssertEqual(result.objectValue?["localIndex"]?.objectValue?["indexedMessageCount"], 4)

        let newest = try XCTUnwrap(result.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(newest["@id"], "V10:1:3")
        XCTAssertEqual(newest["mailbox"], "V10:1")
        XCTAssertEqual(newest["subject"], "Budget follow-up")
        XCTAssertEqual(newest["sender"]?.objectValue?["email"], "alice@example.com")
        // The index stores seconds since 1970, so another epoch would shift this date by years.
        XCTAssertEqual(newest["dateReceived"], "2026-01-16T09:00:00Z")
        XCTAssertEqual(newest["isRead"], false)
    }

    func testSearchFiltersCombine() async throws {
        let alice = try await call("mail_messages_search", ["sender": "ALICE", "subject": "budget"])
        XCTAssertEqual(rowIDs(alice), [3, 1])

        let unread = try await call("mail_messages_search", ["isRead": false])
        XCTAssertEqual(rowIDs(unread), [3, 1])

        let archive = try await call("mail_messages_search", ["mailbox": "V10:2"])
        XCTAssertEqual(rowIDs(archive), [4])
        XCTAssertEqual(archive.objectValue?["localIndex"]?.objectValue?["indexedMessageCount"], 1)

        do {
            _ = try await call("mail_messages_search", ["mailbox": "V10:99"])
            XCTFail("A mailbox that is not in the index must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("mailbox does not exist in the local index"))
        }
    }

    func testSearchDateRangeIncludesStartAndExcludesEnd() async throws {
        let day = try await call(
            "mail_messages_search",
            ["start": "2026-01-15T00:00:00Z", "end": "2026-01-16T00:00:00Z"]
        )
        XCTAssertEqual(rowIDs(day), [2, 1])

        let bounds = try await call(
            "mail_messages_search",
            ["start": "2026-01-15T09:00:00Z", "end": "2026-01-15T12:00:00Z"]
        )
        XCTAssertEqual(rowIDs(bounds), [1])

        let offset = try await call(
            "mail_messages_search",
            ["start": "2026-01-15T10:00:00+01:00", "end": "2026-01-15T13:00:00+01:00"]
        )
        XCTAssertEqual(rowIDs(offset), [1])

        do {
            _ = try await call("mail_messages_search", ["start": "2026-01-16", "end": "2026-01-15T00:00:00Z"])
            XCTFail("A start date after the end date must fail.")
        } catch {
            XCTAssertEqual(String(describing: error), "Invalid argument: start must be before end")
        }
    }

    func testDateOnlyRangeIncludesTheWholeLocalDay() async throws {
        let calendar = Calendar.current
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 15)))
        let expected = MailFixture.rows
            .filter { calendar.isDate($0.date, inSameDayAs: day) }
            .sorted { $0.date > $1.date }
            .map(\.rowID)

        let result = try await call("mail_messages_search", ["start": "2026-01-15", "end": "2026-01-15"])
        XCTAssertEqual(rowIDs(result), expected)
    }

    func testCursorPagesStayStableWhenMailArrives() async throws {
        let first = try await call("mail_messages_search", ["limit": 3])
        XCTAssertEqual(rowIDs(first), [3, 2, 1])
        let cursor = try XCTUnwrap(first.objectValue?["nextCursor"]?.stringValue)

        // Automatic checkpoints are off, so the new row is only in the write-ahead log.
        try fixture.insert(
            MailFixture.Row(
                rowID: 5,
                mailbox: 1,
                subject: "New arrival",
                sender: "dave@example.com",
                date: MailFixture.date("2026-01-17T09:00:00Z"),
                isRead: false
            )
        )

        let second = try await call("mail_messages_search", ["limit": 3, "cursor": .string(cursor)])
        XCTAssertEqual(rowIDs(second), [4])
        XCTAssertEqual(second.objectValue?["nextCursor"], .null)

        let fresh = try await call("mail_messages_search", ["limit": 3])
        XCTAssertEqual(rowIDs(fresh), [5, 3, 2])

        do {
            _ = try await call("mail_messages_search", ["cursor": "not a cursor"])
            XCTFail("A malformed cursor must fail.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("cursor must be a nextCursor value"))
        }
    }

    func testIndexedMetadataAndRecipientFilters() async throws {
        try fixture.execute(
            """
            ALTER TABLE messages ADD COLUMN flags INTEGER;
            ALTER TABLE addresses ADD COLUMN comment TEXT;
            UPDATE addresses SET comment = 'Pat Example' WHERE ROWID=1;
            CREATE TABLE recipients(message INTEGER, address INTEGER, type INTEGER);
            INSERT INTO recipients VALUES (1,2,0),(1,3,1),(1,4,2);
            UPDATE messages SET flags = (3 << 39) | 16 | 4 WHERE ROWID = 1;
            """
        )
        let page = try await call(
            "mail_messages_search",
            [
                "sender": "Pat", "recipient": "bob", "flagColor": "green", "isReplied": true, "isJunk": false,
            ]
        )
        XCTAssertEqual(rowIDs(page), [1])
        let first = try XCTUnwrap(page.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(first["messageID"], "message-1@example.com")
        XCTAssertEqual(first["sender"]?.objectValue?["name"], "Pat Example")
        XCTAssertEqual(first["isFlagged"], true)
        XCTAssertEqual(first["flagColor"], "green")
        XCTAssertEqual(first["to"]?.arrayValue?.count, 1)
        XCTAssertEqual(first["cc"]?.arrayValue?.count, 1)
        try fixture.writeMessage(rowID: 1, mime: "Message-ID: <message-1@example.com>\n\nBody")
        let read = try await call("mail_messages_read", ["id": "V10:1:1"])
        for field in [
            "messageID", "sender", "to", "cc", "isFlagged", "flagColor", "isReplied", "isForwarded", "isJunk",
        ] {
            XCTAssertEqual(read.objectValue?[field], first[field])
        }
    }

    func testTextFromASearchablePDF() async throws {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        var bounds = CGRect(x: 0, y: 0, width: 300, height: 200)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 20, y: 100)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Appointment")), context)
        context.endPDFPage()
        context.closePDF()
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                Content-Type: multipart/mixed; boundary=b

                --b

                Meeting
                --b
                Content-Type: application/pdf
                Content-Disposition: attachment; filename=invite.pdf
                Content-Transfer-Encoding: base64

                \((data as Data).base64EncodedString())
                --b--
                """
        )
        let result = try await call("mail_attachments_read", ["id": "V10:1:1", "partID": "2", "format": "text"])
        XCTAssertTrue(try XCTUnwrap(result.objectValue?["content"]?.stringValue).contains("Appointment"))
    }

    func testReadCalendarAttachmentWithoutImportingIt() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                Content-Type: multipart/mixed; boundary=b

                --b

                Meeting
                --b
                Content-Type: text/calendar
                Content-Disposition: attachment; filename=invite.ics

                BEGIN:VCALENDAR
                END:VCALENDAR
                --b--
                """
        )
        let raw = try await call("mail_attachments_read", ["id": "V10:1:1", "partID": "2"])
        let text = try await call("mail_attachments_read", ["id": "V10:1:1", "partID": "2", "format": "text"])
        let content = try XCTUnwrap(text.objectValue?["content"]?.stringValue)
        XCTAssertTrue(content.contains("BEGIN:VCALENDAR"))
        XCTAssertEqual(raw.objectValue?["content"], .string(Data(content.utf8).base64EncodedString()))
    }

    func testUnsupportedMetadataFiltersDoNotReportAnEmptyMailbox() async throws {
        for filter in [["isFlagged": Value.bool(false)], ["recipient": Value.string("a@example.test")]] {
            do {
                _ = try await call("mail_messages_search", filter)
                XCTFail("Missing metadata should produce an explicit error")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("does not support"), error.localizedDescription)
            }
        }
    }

    func testReadReturnsTheMessageContent() async throws {
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                From: alice@example.com
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: text/plain; charset=utf-8

                The draft budget is attached.
                --b
                Content-Type: text/csv
                Content-Disposition: attachment; filename="budget.csv"

                item,amount
                --b--
                """
        )

        let search = try await call("mail_messages_search", ["subject": "quarterly"])
        let id = try XCTUnwrap(
            search.objectValue?["itemListElement"]?.arrayValue?.first?.objectValue?["@id"]?.stringValue
        )
        XCTAssertEqual(id, "V10:1:1")

        let result = try await call("mail_messages_read", ["id": .string(id)])
        let content = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(content["@id"], "V10:1:1")
        XCTAssertEqual(content["text"], "The draft budget is attached.")
        XCTAssertEqual(content["encodingFormat"], "text/plain")
        XCTAssertEqual(
            content["attachment"]?.arrayValue,
            [["partID": "2", "name": "budget.csv", "encodingFormat": "text/csv", "isStoredSeparately": false]]
        )
        let headers = try XCTUnwrap(content["headers"]?.arrayValue)
        XCTAssertTrue(headers.contains(["name": "Subject", "value": "Quarterly budget"]))
    }

    func testReadReturnsTheTextOfAPartialMessage() async throws {
        // Mail leaves the body of each part that it stores separately empty,
        // and records the original length in X-Apple-Content-Length.
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                Subject: Quarterly budget
                MIME-Version: 1.0
                Content-Type: multipart/mixed; boundary=b

                --b
                Content-Type: multipart/related; boundary=r

                --r
                Content-Type: text/html; charset=utf-8

                <p>The draft budget is attached.</p><img src="cid:logo">
                --r
                Content-Type: image/png
                Content-Disposition: inline
                Content-Transfer-Encoding: base64
                Content-ID: <logo>
                X-Apple-Content-Length: 2978

                --r--

                --b
                Content-Type: application/pdf; name=budget.pdf
                Content-Disposition: attachment; filename=budget.pdf
                Content-Transfer-Encoding: base64
                X-Apple-Content-Length: 59336

                --b--
                """,
            isPartial: true
        )

        let result = try await call("mail_messages_read", ["id": "V10:1:1"])
        let content = try XCTUnwrap(result.objectValue)
        XCTAssertEqual(content["text"], #"<p>The draft budget is attached.</p><img src="cid:logo">"#)
        XCTAssertEqual(content["encodingFormat"], "text/html")
        XCTAssertEqual(
            content["attachment"]?.arrayValue,
            [
                ["partID": "1.2", "name": .null, "encodingFormat": "image/png", "isStoredSeparately": true],
                ["partID": "2", "name": "budget.pdf", "encodingFormat": "application/pdf", "isStoredSeparately": true],
            ]
        )
    }

    func testReadFailsForAnotherMessageOrAMissingFile() async throws {
        // The file's Message-ID does not match the index row for message 2.
        try fixture.writeMessage(rowID: 2, mime: "Message-ID: <someone-else@example.com>\n\nBody")
        do {
            _ = try await call("mail_messages_read", ["id": "V10:1:2"])
            XCTFail("A file for another message must fail.")
        } catch {
            XCTAssertTrue(error is MailToolError)
        }

        do {
            _ = try await call("mail_messages_read", ["id": "V10:1:3"])
            XCTFail("A message without a file must fail.")
        } catch {
            XCTAssertTrue(error is MailToolError)
        }
    }

    private struct Answer: OutboundConfirming {
        let answer: OutboundConfirmationAnswer

        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            XCTAssertEqual(request.details.map(\.value), MailIndexTests.fields.dropLast().map { $0 })
            XCTAssertEqual(request.body, MailIndexTests.fields.last)
            return answer
        }
    }

    private static let fields = [
        "alias@work.test", "somebody@outside.test", "copy@example.com", "private@example.net", "Subject",
        "Hello\nthere",
    ]

    func testDeliveryScriptCompiles() throws {
        let script = try XCTUnwrap(NSAppleScript(source: MailAutomation.deliverySource))
        var error: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&error), "\(String(describing: error))")
    }

    func testDraftTokensAreBoundToOneConnectionAndExpire() async throws {
        let store = MailDraftStore()
        let connection = UUID()
        let now = ContinuousClock.now
        let draft = try MailDraft(id: 1, connection: connection, sender: Self.fields[0], fields: Self.fields, now: now)
        let token = await store.insert(draft)
        do {
            _ = try await store.take(token, connection: UUID())
            XCTFail("Another connection must not use this draft")
        } catch { XCTAssertEqual(error as? DeliveryError, .unavailable) }
        do {
            _ = try await store.take(token, connection: connection, now: now.advanced(by: .seconds(601)))
            XCTFail("Expired")
        } catch { XCTAssertEqual(error as? DeliveryError, .unavailable) }
    }

    func testChangedDraftCannotBeApproved() throws {
        let draft = try MailDraft(id: 1, connection: UUID(), sender: Self.fields[0], fields: Self.fields)
        for index in Self.fields.indices {
            var changed = Self.fields
            changed[index] += "x"
            XCTAssertThrowsError(try draft.approval(for: changed))
        }
        var invalid = Self.fields
        invalid[4] = "subject\nTo: hidden@example.com"
        XCTAssertThrowsError(try MailDraft(id: 1, connection: UUID(), sender: Self.fields[0], fields: invalid))
        invalid[4] = String(repeating: "a", count: 250)
        XCTAssertThrowsError(try MailDraft(id: 1, connection: UUID(), sender: Self.fields[0], fields: invalid))
    }

    func testDeliveryRequiresAnOptInBeyondAutomation() throws {
        let service = MailService(
            confirmer: Answer(answer: .approved),
            sendingEnabled: { false },
            automationEnabled: { true }
        )
        XCTAssertFalse(service.isToolListed("mail_send"))
    }

    func testOneApprovalCoversOnlyOneSubmission() async throws {
        for answer in [OutboundConfirmationAnswer.declined, .timedOut, .busy, .approved] {
            let service = MailService(
                confirmer: Answer(answer: answer),
                sendingEnabled: { true },
                automationEnabled: { true }
            ) { call in
                switch call.name {
                case "senders": return ["primary@example.com", Self.fields[0]]
                case "openDraft":
                    XCTAssertEqual(call.parameters.first, .string(Self.fields[0]))
                    return ["draft", "123"]
                case "reviewDraft": return Self.fields
                case "deliverDraft":
                    XCTAssertEqual(answer, .approved)
                    XCTAssertEqual(call.parameters, [.string("123"), .strings(Self.fields)])
                    return ["submitted"]
                default: XCTFail(call.name); return []
                }
            }

            try await ToolCallContext.$connectionID.withValue(UUID()) {
                let draft = try await service.call(
                    tool: "mail_compose",
                    with: [
                        "sender": .string(Self.fields[0]), "to": .string(Self.fields[1]),
                        "cc": .string(Self.fields[2]), "bcc": .string(Self.fields[3]),
                        "subject": .string(Self.fields[4]), "body": .string(Self.fields[5]),
                    ]
                )
                let token = try XCTUnwrap(draft?.objectValue?["draftID"])
                do {
                    let result = try await service.call(tool: "mail_send", with: ["draftID": token])
                    XCTAssertEqual(answer, .approved)
                    XCTAssertEqual(result?.objectValue?["status"], "submittedToMail")
                } catch {
                    XCTAssertNotEqual(answer, .approved)
                    XCTAssertTrue(error is OutboundConfirmationError)
                }
                do {
                    _ = try await service.call(tool: "mail_send", with: ["draftID": token])
                    XCTFail("Must consume the token even on decline")
                } catch { XCTAssertEqual(error as? DeliveryError, .unavailable) }
            }
        }
    }

    func testQueuedOperationsRespectRevokedPermissions() throws {
        let suite = "MailTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "mailEnabled")
        defaults.set(true, forKey: MailService.automationKey)
        try MailAutomation.checkAccess(for: "moveMessage", defaults: defaults)
        defaults.set(try JSONEncoder().encode(["mail_messages_move"]), forKey: "disabledTools")
        XCTAssertThrowsError(try MailAutomation.checkAccess(for: "moveMessage", defaults: defaults))
        try MailAutomation.checkAccess(for: "updateMessage", defaults: defaults)
        defaults.set(false, forKey: "isEnabled")
        XCTAssertThrowsError(try MailAutomation.checkAccess(for: "updateMessage", defaults: defaults))
    }

    func testNewTextPrecedesNestedQuotesInBothAlternatives() throws {
        for (text, html) in [
            ("Earlier\n> Older\n>> Oldest\nEarlier again", false),
            (
                "<html><body>Earlier<blockquote>Older<blockquote>Oldest</blockquote></blockquote>Earlier again</body></html>",
                true
            ),
        ] {
            let original = MailMIME.Original(
                messageID: "parent@example.org",
                references: ["<root@example.org>"],
                author: "person@example.org",
                content: text,
                isHTML: html
            )
            let result = try MailMIME.alternatives(body: "New <text>\n2 & 3", original: original)
            XCTAssertTrue(result.plain.hasPrefix("New <text>\r\n2 & 3\r\n\r\nperson@example.org wrote:"))
            XCTAssertTrue(
                result.plain.hasSuffix("> Earlier\r\n>> Older\r\n>>> Oldest\r\n> Earlier again"),
                result.plain
            )
            let first = try XCTUnwrap(result.html.range(of: "<blockquote"))
            XCTAssertTrue(result.html[..<first.lowerBound].contains("New &lt;text&gt;"))
            XCTAssertTrue(result.html[..<first.lowerBound].contains("2 &amp; 3"))
            XCTAssertEqual(result.html.components(separatedBy: "<blockquote").count, 4)
            XCTAssertEqual(result.html.components(separatedBy: "</blockquote>").count, 4)
            XCTAssertFalse(result.html[first.lowerBound...].contains("New &lt;text&gt;"))
        }
    }

    func testMIMERejectsInjectedHeadersAndLinksNeverBecomeActiveMarkup() throws {
        let original = MailMIME.Original(
            messageID: "parent@example.org",
            references: [],
            author: "person@example.org",
            content:
                "<html><body><a href='https://example.org'>Text</a><script>hidden</script><img src='http://example.org'></body></html>",
            isHTML: true
        )
        let text = try MailMIME.alternatives(body: "<blockquote>Hi", original: original)
        XCTAssertFalse(text.html.contains("href"))
        XCTAssertFalse(text.html.contains("hidden"))
        XCTAssertFalse(text.html.contains("<img"))
        XCTAssertTrue(text.html.contains("&lt;blockquote&gt;"))
        XCTAssertThrowsError(
            try MailMIME.render(
                from: "team@example.org",
                to: "other@example.org",
                subject: "hello\r\nBcc: other@example.org",
                body: "test",
                original: nil,
                id: UUID()
            )
        )
        for invalid in ["to@example.org,foo@example.org", "foo@example.com\nBcc:x", "name <foo@example.com>", "a@*"] {
            XCTAssertThrowsError(try MailPolicy.address(invalid))
        }
    }

    func testUnattendedSubmissionUsesOneExactRuleAndRFCReplyHeaders() async throws {
        let suite = "MailTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let rule = MailPolicy(
            id: UUID(),
            client: "trusted-record",
            clientIssuedAt: Date(),
            sender: "alias@work.test",
            recipient: "person@outside.test",
            host: "smtp.work.test",
            port: 587,
            username: "main@work.test"
        )
        XCTAssertEqual(rule.endpoint, "smtp://smtp.work.test:587")
        try fixture.writeMessage(
            rowID: 1,
            mime: """
                Message-ID: <message-1@example.com>
                References: <earlier@outside.test>
                From: Person <person@outside.test>
                To: alias@work.test
                Subject: Hello

                One
                > Two
                """
        )
        let transport = MailSubmission(enabled: { true }, rules: { [rule] }, attempts: MailAttempts(suite: suite)) {
            profile,
            bytes in
            XCTAssertEqual(profile, rule)
            let raw = String(decoding: bytes, as: UTF8.self)
            XCTAssertTrue(raw.contains("In-Reply-To: <message-1@example.com>"))
            XCTAssertTrue(raw.contains("References: <earlier@outside.test>\r\n <message-1@example.com>"))
            XCTAssertTrue(raw.contains("From: alias@work.test\r\nTo: person@outside.test"))
            let file = Data("\(bytes.count)\n".utf8) + bytes
            let parsed = try Envelope.Content(emlx: file)
            XCTAssertTrue(parsed.body.hasPrefix("Thanks!"))
            XCTAssertTrue(parsed.body.contains(">> Two"))
            XCTAssertEqual(parsed.headers.first { $0.name == "Subject" }?.value, "Re: Hello")
        }
        let service = MailService(mailDirectoryURL: fixture.root, automatic: transport, automationEnabled: { true }) {
            call in
            switch call.name {
            case "originalRecipients": return ["alias@work.test"]
            case "originalSenders": return ["main@work.test", "alias@work.test"]
            case "replyDestination": return ["person@outside.test"]
            default: XCTFail("No drafts or Mail sends are allowed on this route"); return []
            }
        }
        let args: [String: Value] = [
            "requestID": .string(UUID().uuidString), "body": "Thanks!", "replyTo": "V10:1:1",
            "messageID": "message-1@example.com",
        ]
        for client in [nil, "someone else"] {
            await ToolCallContext.$trustedRecordID.withValue(client) {
                do {
                    _ = try await service.call(tool: "mail_send_automatic", with: args)
                    XCTFail("Untrusted client")
                } catch { XCTAssertEqual(error as? AutomaticMailError, .notAllowed) }
            }
        }
        try await ToolCallContext.$trustedRecordID.withValue(rule.client) {
            do {
                _ = try await service.call(
                    tool: "mail_send_automatic",
                    with: args.merging(["bcc": "hidden@work.test"]) { _, rhs in rhs }
                )
                XCTFail("Unapproved recipient")
            } catch { XCTAssertEqual(error as? AutomaticMailError, .invalid) }
            let preview = try await service.call(tool: "mail_send_automatic", with: args)
            XCTAssertEqual(preview?.objectValue?["status"], "preview")
            XCTAssertEqual(preview?.objectValue?["to"], "person@outside.test")
            let send = args.merging(["submit": true]) { _, rhs in rhs }
            let result = try await service.call(tool: "mail_send_automatic", with: send)
            XCTAssertEqual(result?.objectValue?["status"], "acceptedBySMTP")
            do {
                _ = try await service.call(tool: "mail_send_automatic", with: send)
                XCTFail("Repeated message")
            } catch { XCTAssertEqual(error as? AutomaticMailError, .duplicate) }
        }
    }

    func testNewMessagesUseTheSelectedAccountAndRejectWrongDestinations() async throws {
        for (index, address) in ["alias@work.test", "main@personal.test", "other@example.net"].enumerated() {
            let suite = "MailTests-\(UUID().uuidString)"
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let rule = MailPolicy(
                id: UUID(),
                client: "verified",
                clientIssuedAt: Date(),
                sender: address,
                recipient: "one@outside.test",
                host: "smtp.provider.test",
                port: 465,
                username: "user"
            )
            XCTAssertEqual(rule.endpoint, "smtps://smtp.provider.test:465")
            let transport = MailSubmission(enabled: { true }, rules: { [rule] }, attempts: MailAttempts(suite: suite)) {
                profile,
                data in
                XCTAssertEqual(profile.sender, address)
                XCTAssertTrue(
                    String(decoding: data, as: UTF8.self).hasPrefix("From: \(address)\r\nTo: one@outside.test\r\n")
                )
            }
            let service = MailService(automatic: transport, automationEnabled: { true }) { call in
                XCTAssertEqual(call.name, "senders")
                return ["alias@work.test", "main@personal.test", "other@example.net"]
            }
            var input: [String: Value] = [
                "requestID": .string(UUID().uuidString), "sender": .string(address), "to": "unapproved@example.com",
                "subject": "Rückfrage \(index)", "body": "Hello!", "submit": true,
            ]
            try await ToolCallContext.$trustedRecordID.withValue(rule.client) {
                do {
                    _ = try await service.call(tool: "mail_send_automatic", with: input)
                    XCTFail("No rule for this recipient")
                } catch { XCTAssertEqual(error as? AutomaticMailError, .notAllowed) }
                input["to"] = .string(rule.recipient)
                let result = try await service.call(tool: "mail_send_automatic", with: input)
                XCTAssertEqual(result?.objectValue?["sender"], .string(address))
            }
        }
    }

    func testRevokedClientDoesNotRegainDeliveryRulesOnReapproval() throws {
        let storage = InMemoryClientRecordStorage()
        var record = ClientRecord(id: "record", name: "Client", issuedAt: Date(), isTrusted: true)
        let rule = MailPolicy(
            id: UUID(),
            client: record.id,
            clientIssuedAt: record.issuedAt,
            sender: "alias@work.test",
            recipient: "one@outside.test",
            host: "smtp.provider.test",
            port: 587,
            username: "user"
        )
        let rules = try JSONDecoder().decode([MailPolicy].self, from: JSONEncoder().encode([rule]))
        try storage.save(record)
        XCTAssertEqual(try MailSubmission.activeRules(rules, storage: storage), [rule])
        try storage.delete(id: record.id)
        XCTAssertTrue(try MailSubmission.activeRules(rules, storage: storage).isEmpty)
        record.issuedAt.addTimeInterval(1)
        try storage.save(record)
        XCTAssertTrue(try MailSubmission.activeRules(rules, storage: storage).isEmpty)
        storage.error = AutomaticMailError.notAllowed
        XCTAssertThrowsError(try MailSubmission.activeRules(rules, storage: storage))
    }

    func testAutomaticAttemptLimitsPersistAcrossRecreation() async throws {
        let suite = "MailTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let attempts = MailAttempts(suite: suite)
        let now = Date()
        try await attempts.reserve(UUID(), fingerprint: Data([1]), now: now)
        try await attempts.reserve(UUID(), fingerprint: Data([2]), now: now)
        do {
            try await MailAttempts(suite: suite).reserve(UUID(), fingerprint: Data([1]), now: now)
            XCTFail("Duplicate content")
        } catch { XCTAssertEqual(error as? AutomaticMailError, .duplicate) }
        do {
            try await attempts.reserve(UUID(), fingerprint: Data([3]), now: now)
            XCTFail("Burst")
        } catch { XCTAssertEqual(error as? AutomaticMailError, .limit) }
        try await attempts.reserve(UUID(), fingerprint: Data([3]), now: now.addingTimeInterval(61))
    }

    func testAutomationRequiresSeparateOptIn() async throws {
        let off = MailService(automationEnabled: { false })
        for name in ["mail_messages_move", "mail_messages_update", "mail_senders_list"] {
            XCTAssertFalse(off.isToolListed(name))
            let result = try await off.call(tool: name, with: [:])
            XCTAssertNil(result)
        }
        let compose = try XCTUnwrap(off.tools.first { $0.name == "mail_compose" })
        XCTAssertFalse(try compose.definitionJSON().contains("replyTo"))
        do {
            _ = try await compose(["replyTo": "V10:1:1"])
            XCTFail("Must not fall back to mailto")
        } catch { XCTAssertEqual(error as? MailActionError, .disabled) }
    }

    func testAppleMailFieldCheckIsExactIncludingCaseAndWhitespace() async throws {
        let expected = ["A@example.test", "abc@example.test", "Grüße", "First\nSecond 👋"]
        for index in -1 ..< expected.count {
            var actual = expected
            if index >= 0 {
                actual[index] = ["a@example.test", "abd@example.test", "Grusse", "First\nSecond 👋 "][index]
            }
            // Only the pure comparison subroutine runs. It sends no events to Mail.
            let result = try await NSAppleScript.execute(
                MailSubmission.nativeSource,
                calling: .init("exactFields", [.strings(expected), .strings(actual)])
            )
            XCTAssertEqual(result.booleanValue, index == -1)
        }
    }

    private func nativeRule() -> MailPolicy {
        MailPolicy(
            id: UUID(),
            client: "test",
            clientIssuedAt: Date(),
            sender: "alias@work.test",
            recipient: "person@outside.test",
            host: "",
            port: 0,
            username: "",
            transport: .appleMail
        )
    }

    func testNativeApprovalIsBoundToRouteAndDestination() throws {
        let rule = nativeRule()
        try rule.validate()
        let persisted = try JSONDecoder().decode(MailPolicy.self, from: JSONEncoder().encode(rule))
        XCTAssertEqual(persisted.approvalIdentifier, rule.approvalIdentifier)
        var changed = rule
        changed.transport = nil
        XCTAssertThrowsError(try changed.validate())
        XCTAssertNotEqual(changed.approvalIdentifier, rule.approvalIdentifier)
        let other = MailPolicy(
            id: rule.id,
            client: rule.client,
            clientIssuedAt: rule.clientIssuedAt,
            sender: rule.sender,
            recipient: "other@outside.test",
            host: "",
            port: 0,
            username: "",
            transport: .appleMail
        )
        XCTAssertNotEqual(other.approvalIdentifier, rule.approvalIdentifier)
    }

    func testNativeRoutePreviewsAndNeverRetriesOrSwitchesToSMTP() async throws {
        let suite = "MailTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let rule = nativeRule()
        let attempts = MailAttempts(suite: suite)
        let called = expectation(description: "Only the two explicit submissions")
        called.expectedFulfillmentCount = 2
        let transport = MailSubmission(
            enabled: { true },
            rules: { [rule] },
            attempts: attempts,
            submitNative: { policy, subject, body in
                XCTAssertEqual(policy, rule)
                XCTAssertEqual(body, "One\nTwo")
                called.fulfill()
                if subject == "Timeout" { throw AutomaticMailError.nativeUnknown }
            }
        ) { _, _ in XCTFail("No SMTP fallback") }
        let service = MailService(automatic: transport, automationEnabled: { true }) { call in
            XCTAssertEqual(call.name, "senders")
            return ["different@personal.test", rule.sender]
        }
        try await ToolCallContext.$trustedRecordID.withValue(rule.client) {
            var args: [String: Value] = [
                "requestID": .string(UUID().uuidString), "sender": .string(rule.sender),
                "to": .string(rule.recipient), "subject": "Test", "body": "One\r\nTwo",
            ]
            let preview = try await service.call(tool: "mail_send_automatic", with: args)
            XCTAssertEqual(preview?.objectValue?["transport"], "appleMail")
            XCTAssertEqual(preview?.objectValue?["status"], "preview")
            args["submit"] = true
            let result = try await service.call(tool: "mail_send_automatic", with: args)
            XCTAssertEqual(result?.objectValue?["status"], "submittedToMail")
            args["subject"] = "Timeout"
            for expected in [AutomaticMailError.nativeUnknown, .duplicate] {
                args["requestID"] = .string(UUID().uuidString)
                do {
                    _ = try await service.call(tool: "mail_send_automatic", with: args)
                    XCTFail("Unexpected submission")
                } catch { XCTAssertEqual(error as? AutomaticMailError, expected) }
                args["body"] = "One\nTwo"
            }
        }
        await fulfillment(of: [called], timeout: 1)
    }

    func testNativeRuleCannotTurnReplyIntoNewMessage() async throws {
        let rule = nativeRule()
        let suite = "MailTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let transport = MailSubmission(
            enabled: { true },
            rules: { [rule] },
            attempts: MailAttempts(suite: suite),
            submitNative: { _, _, _ in XCTFail("No native reply") }
        ) { _, _ in XCTFail("No SMTP fallback") }
        let service = MailService(mailDirectoryURL: fixture.root, automatic: transport, automationEnabled: { true }) {
            call in
            switch call.name {
            case "originalRecipients", "originalSenders": return [rule.sender]
            case "replyDestination": return [rule.recipient]
            default: XCTFail("No draft"); return []
            }
        }
        await ToolCallContext.$trustedRecordID.withValue(rule.client) {
            do {
                _ = try await service.call(
                    tool: "mail_send_automatic",
                    with: [
                        "submit": true,
                        "requestID": .string(UUID().uuidString), "body": "Thanks", "replyTo": "V10:1:1",
                        "messageID": "message-1@example.com",
                    ]
                )
                XCTFail("No submission")
            } catch { XCTAssertEqual(error as? AutomaticMailError, .nativeReply) }
        }
    }

    func testFlowedTextQuoteDepthAndSignature() throws {
        var original = MailMIME.Original(
            messageID: "one@test.test",
            references: [],
            author: "one@test.test",
            content: "One \r\ntwo\r\n> Older \r\n> words\r\n>> Deep \r\n> Back\r\n-- \r\nName\r\n > literal",
            isHTML: false,
            flowedDeleteSpace: false
        )
        XCTAssertEqual(try MailMIME.originalLines(original).map(\.depth), [1, 2, 3, 2, 1, 1, 1])
        XCTAssertEqual(
            try MailMIME.originalLines(original).map(\.text),
            ["One two", "Older words", "Deep ", "Back", "-- ", "Name", "> literal"]
        )
        original.flowedDeleteSpace = true
        XCTAssertEqual(try MailMIME.originalLines(original).first?.text, "Onetwo")
    }

    func testAmbiguousAndUnsafeQuotingIsRefused() throws {
        for text in [
            "  > Already quoted", "Hello\r\n> Old", "Hi\u{2028}> Old", String(repeating: "\n", count: 12500) + "text",
        ] {
            XCTAssertThrowsError(try MailMIME.alternatives(body: text, original: nil))
        }
        for content in [
            "<div id='divRplyFwdMsg'>Old</div>", "<div class='gmail_quote'>Old</div>",
            "<div>Hidden&#x202e; text</div>", "<div hidden='hidden'>Hidden</div>",
        ] {
            let original = MailMIME.Original(
                messageID: "a@test.test",
                references: [],
                author: "one@test.test",
                content: content,
                isHTML: true
            )
            XCTAssertThrowsError(try MailMIME.alternatives(body: "New", original: original), content)
        }
    }

    func testNestedHTMLDoesNotCountLiteralMarkersTwice() throws {
        let original = MailMIME.Original(
            messageID: "a@test.test",
            references: [],
            author: "one@test.test",
            content:
                "<div>First</div><div style='display: none'>hidden</div><blockquote>&gt; symbol</blockquote><div>Back</div>",
            isHTML: true
        )
        let rows = try MailMIME.originalLines(original)
        XCTAssertEqual(rows.map(\.depth), [1, 2, 1])
        XCTAssertEqual(rows.map(\.text), ["First", "> symbol", "Back"])
    }

    func testNativeSubmissionCompiles() throws {
        let script = try XCTUnwrap(NSAppleScript(source: MailSubmission.nativeSource))
        var error: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&error), "\(String(describing: error))")
    }

    func testAutomationCompilesAndContainsNoSendOrDeleteCommand() throws {
        let script = try XCTUnwrap(NSAppleScript(source: MailAutomation.source))
        var error: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&error), "\(String(describing: error))")
        XCTAssertFalse(MailAutomation.source.contains("set content of draftRef to"))
        XCTAssertTrue(MailAutomation.source.contains("set character 1 of content of draftRef"))
        for forbidden in ["send ", "delete ", "do shell script", "System Events", "run script"] {
            XCTAssertFalse(MailAutomation.source.contains(forbidden))
        }
    }

    func testReplyFromAnAliasUsesOnlyThatRecipient() async throws {
        service = MailService(mailDirectoryURL: fixture.root, automationEnabled: { true }) { call in
            switch call.name {
            case "originalSenders": return ["primary@example.com", "alias@other.test"]
            case "originalRecipients": return ["Alias@other.test", "somebody@outside.test"]
            case "openReply":
                XCTAssertEqual(
                    call.parameters,
                    [
                        .string(MailFixture.accountID), .strings(["INBOX"]), .string("1"),
                        .string("message-1@example.com"), .string("alias@other.test"), .string("Thank you.\nBest"),
                    ]
                )
                return ["draft"]
            default: XCTFail(call.name); return []
            }
        }
        let draft = try await call(
            "mail_compose",
            [
                "replyTo": "V10:1:1", "messageID": "<message-1@example.com>", "body": "Thank you.\nBest",
            ]
        )
        XCTAssertEqual(draft.objectValue?["sender"], "alias@other.test")
        XCTAssertEqual(draft.objectValue?["sent"], false)
    }

    func testNoGuessingBetweenAccountsOrAliases() throws {
        let configured = ["one@example.org", "two@elsewhere.test"]
        func pick(_ requested: String?, _ recipients: [String]) throws -> String {
            try MailAutomation.sender(requested, recipients: recipients, configured: configured)
        }
        XCTAssertThrowsError(try pick(nil, []))
        XCTAssertThrowsError(try pick(nil, configured))
        XCTAssertThrowsError(try pick("unknown@example.org", []))
        XCTAssertThrowsError(try pick(configured[1], [configured[0]]))
        XCTAssertEqual(try pick(configured[1], configured), configured[1])
        XCTAssertEqual(try pick(configured[1], []), configured[1])
        XCTAssertThrowsError(try MailAutomation.addresses("one@example.org\nBcc: other@example.org"))
        XCTAssertThrowsError(try MailAutomation.addresses("a@b,"))
    }

    func testInvalidWritesNeverReachMail() async throws {
        service = MailService(mailDirectoryURL: fixture.root, automationEnabled: { true }) { _ in
            XCTFail("Unexpected Mail access")
            return []
        }
        let target: [String: Value] = ["id": "V10:1:1", "messageID": "message-1@example.com"]
        for (tool, args): (String, [String: Value]) in [
            ("mail_messages_move", ["destination": "delete"]),
            ("mail_messages_move", ["destination": "archive", "id": "V10:2:1"]),
            ("mail_messages_move", ["destination": "junk", "messageID": "stale@example.com"]),
            ("mail_messages_update", [:]),
            ("mail_messages_update", ["isRead": "false"]),
            ("mail_messages_update", ["flagColor": "pink"]),
            ("mail_messages_update", ["flagColor": "blue", "isFlagged": false]),
        ] {
            do {
                _ = try await call(tool, target.merging(args) { _, value in value })
                XCTFail("Invalid request")
            } catch {}
        }
    }

    func testMovesAndFlagChangesUseFixedHandlers() async throws {
        service = MailService(mailDirectoryURL: fixture.root, automationEnabled: { true }) { call in
            XCTAssertEqual(
                Array(call.parameters.prefix(4)),
                [
                    .string(MailFixture.accountID), .strings(["INBOX"]), .string("1"), .string("message-1@example.com"),
                ]
            )
            if call.name == "moveMessage" {
                XCTAssertEqual(call.parameters.last, .string("archive"))
                return ["moved"]
            }
            XCTAssertEqual(call.name, "updateMessage")
            XCTAssertEqual(
                Array(call.parameters.dropFirst(4)),
                [
                    .boolean(true), .boolean(false), .boolean(true), .boolean(true), .string("2"),
                ]
            )
            return ["updated"]
        }
        _ = try await call(
            "mail_messages_move",
            [
                "id": "V10:1:1", "messageID": "message-1@example.com", "destination": "archive",
            ]
        )
        _ = try await call(
            "mail_messages_update",
            [
                "id": "V10:1:1", "messageID": "message-1@example.com", "flagColor": "yellow", "isRead": false,
            ]
        )
    }

    private func call(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> Value {
        let result = try await service.call(tool: tool, with: arguments)
        return try XCTUnwrap(result, "No tool is named \(tool).")
    }

    /// Returns the message row identifiers of a search result, in order.
    private func rowIDs(_ result: Value) -> [Int64] {
        (result.objectValue?["itemListElement"]?.arrayValue ?? []).compactMap {
            $0.objectValue?["@id"]?.stringValue.flatMap(Envelope.Message.Identifier.init)?.rowID
        }
    }
}

/// A synthetic Mail folder with one store, `V10`, one account, and two mailboxes.
///
/// The index uses WAL journal mode with automatic checkpoints off,
/// so rows stay in the write-ahead log while the writer connection is open.
/// As in Mail's index, `date_received` holds seconds since 1970.
/// Deinitialization closes the writer and removes the folder.
private final class MailFixture {
    struct Failure: Error {
        let message: String
    }

    /// A message row in the synthetic index.
    struct Row {
        let rowID: Int64
        let mailbox: Int64
        let subject: String
        let sender: String
        let date: Date
        let isRead: Bool
    }

    static let accountID = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"

    /// The messages in the index. Mailbox 1 is the inbox and mailbox 2 is the archive.
    static let rows = [
        Row(
            rowID: 1,
            mailbox: 1,
            subject: "Quarterly budget",
            sender: "alice@example.com",
            date: date("2026-01-15T09:00:00Z"),
            isRead: false
        ),
        Row(
            rowID: 2,
            mailbox: 1,
            subject: "Lunch plans",
            sender: "bob@example.com",
            date: date("2026-01-15T12:00:00Z"),
            isRead: true
        ),
        Row(
            rowID: 3,
            mailbox: 1,
            subject: "Budget follow-up",
            sender: "alice@example.com",
            date: date("2026-01-16T09:00:00Z"),
            isRead: false
        ),
        Row(
            rowID: 4,
            mailbox: 2,
            subject: "Old receipt",
            sender: "carol@example.com",
            date: date("2025-12-01T00:00:00Z"),
            isRead: true
        ),
    ]

    /// The Mail folder.
    let root: URL
    private var writer: OpaquePointer?

    /// The store directory.
    var version: URL { root.appendingPathComponent("V10") }
    /// The `.mbox` folder of the inbox, which Mail names after the account UUID.
    var inbox: URL { version.appendingPathComponent("\(Self.accountID)/INBOX.mbox") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mailData = version.appendingPathComponent("MailData")
        try FileManager.default.createDirectory(
            at: mailData.appendingPathComponent("Signatures"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: inbox.appendingPathComponent("Data/Messages"),
            withIntermediateDirectories: true
        )
        let accounts = [Self.accountID: ["AccountURL": "imap://alice%40example.com@imap.example.com"]]
        try PropertyListSerialization.data(fromPropertyList: accounts, format: .xml, options: 0)
            .write(to: mailData.appendingPathComponent("Signatures/AccountsMap.plist"))

        guard sqlite3_open(mailData.appendingPathComponent("Envelope Index").path, &writer) == SQLITE_OK else {
            throw Failure(message: "The index could not be created.")
        }
        try execute(
            """
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE messages (ROWID INTEGER PRIMARY KEY, mailbox INTEGER, subject INTEGER, sender INTEGER, date_received INTEGER, read INTEGER, message_id TEXT);
            CREATE TABLE mailboxes (ROWID INTEGER PRIMARY KEY, url TEXT);
            CREATE TABLE subjects (ROWID INTEGER PRIMARY KEY, subject TEXT);
            CREATE TABLE addresses (ROWID INTEGER PRIMARY KEY, address TEXT);
            CREATE TABLE labels (message_id INTEGER, mailbox_id INTEGER);
            INSERT INTO mailboxes VALUES (1, 'imap://\(Self.accountID)/INBOX'), (2, 'imap://\(Self.accountID)/Archive');
            """
        )
        for row in Self.rows {
            try insert(row)
        }
    }

    deinit {
        sqlite3_close(writer)
        try? FileManager.default.removeItem(at: root)
    }

    /// Adds a message through the writer connection, with its own subject and address rows.
    func insert(_ row: Row) throws {
        try execute(
            """
            INSERT INTO subjects VALUES (\(row.rowID), '\(row.subject)');
            INSERT INTO addresses VALUES (\(row.rowID), '\(row.sender)');
            INSERT INTO messages VALUES (\(row.rowID), \(row.mailbox), \(row.rowID), \(row.rowID), \
            \(Int(row.date.timeIntervalSince1970)), \(row.isRead ? 1 : 0), 'message-\(row.rowID)@example.com');
            """
        )
    }

    /// Writes the `.emlx` file of an inbox message: a byte count, the MIME message, and a property list.
    /// - Parameter isPartial: Whether to write a `.partial.emlx` file, as Mail does
    ///   when it stores some parts of the message in separate files.
    func writeMessage(rowID: Int64, mime: String, isPartial: Bool = false) throws {
        let payload = Data(mime.utf8)
        let data = Data("\(payload.count)\n".utf8) + payload + Data("\n<plist version=\"1.0\"><dict/></plist>\n".utf8)
        let name = isPartial ? "\(rowID).partial.emlx" : "\(rowID).emlx"
        try data.write(to: inbox.appendingPathComponent("Data/Messages/\(name)"))
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(writer)))
        }
    }

    /// Returns the date for an ISO 8601 timestamp with a time zone.
    static func date(_ string: String) -> Date {
        ISO8601DateFormatter().date(from: string) ?? .distantPast
    }
}
