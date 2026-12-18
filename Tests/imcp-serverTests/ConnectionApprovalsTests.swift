import XCTest

/// Tests for the limits on connection approval requests.
final class ConnectionApprovalsTests: XCTestCase {
    private typealias Queue = ApprovalQueue<String, Int>

    private let start = ContinuousClock.Instant.now
    private let policy = ApprovalPolicy(
        maximumUnapprovedConnections: 4,
        maximumOpenDialogs: 2,
        maximumWaitingConnections: 3,
        expiry: .seconds(120),
        denialCooldown: .seconds(30)
    )

    private func enqueue(
        _ queue: inout Queue,
        key: String,
        cooldownKey: String? = nil,
        waiter: Int,
        after offset: Duration = .zero
    ) -> Queue.Admission {
        queue.enqueue(
            key: key,
            cooldownKey: cooldownKey ?? key,
            request: key,
            id: waiter,
            waiter: waiter,
            now: start.advanced(by: offset)
        )
    }

    func testCredentialSetupHoldsExistingAndIncomingRequests() {
        var queue = Queue()
        _ = enqueue(&queue, key: "first", waiter: 1)
        _ = enqueue(&queue, key: "second", waiter: 2)
        XCTAssertEqual(queue.shownCount, 1)
        queue.pausePresentation()
        XCTAssertTrue(queue.resolve(key: "first", approved: true, now: start).promoted.isEmpty)
        _ = enqueue(&queue, key: "third", waiter: 3)
        XCTAssertEqual(queue.shownCount, 0)
        XCTAssertEqual(queue.waitingCount, 2)
        XCTAssertEqual(queue.resumePresentation().map(\.key), ["second"])
        XCTAssertEqual(queue.cancel(id: 2).resolution.promoted.map(\.key), ["third"])
    }

    func testPausedRequestsStillExpireAndDisconnect() {
        var queue = Queue()
        queue.pausePresentation()
        _ = enqueue(&queue, key: "one", waiter: 1)
        _ = enqueue(&queue, key: "two", waiter: 2)
        XCTAssertEqual(queue.cancel(id: 1).waiter, 1)
        XCTAssertEqual(queue.expire(now: start.advanced(by: .seconds(121))).removed.map(\.key), ["two"])
        XCTAssertTrue(queue.resumePresentation().isEmpty)
        XCTAssertEqual(queue.waitingCount, 0)
    }

    // MARK: - Admission

    func testRejectsConnectionsWhileDisabled() {
        XCTAssertEqual(
            ConnectionAdmission.decide(isEnabled: false, unapprovedCount: 0, policy: policy),
            .reject(.disabled)
        )
        XCTAssertEqual(ConnectionAdmission.decide(isEnabled: true, unapprovedCount: 0, policy: policy), .accept)
    }

    func testRejectsConnectionsBeyondUnapprovedLimit() {
        XCTAssertEqual(ConnectionAdmission.decide(isEnabled: true, unapprovedCount: 3, policy: policy), .accept)
        XCTAssertEqual(
            ConnectionAdmission.decide(isEnabled: true, unapprovedCount: 4, policy: policy),
            .reject(.tooManyUnapproved)
        )
    }

    // MARK: - Dialogs

    func testQueuesRequestsBeyondOpenDialogLimit() {
        var queue = Queue(policy: policy)
        XCTAssertEqual(enqueue(&queue, key: "a", waiter: 1), .show(deadline: start + .seconds(120)))
        XCTAssertEqual(enqueue(&queue, key: "b", waiter: 2), .show(deadline: start + .seconds(120)))
        XCTAssertEqual(
            enqueue(&queue, key: "c", waiter: 3, after: .seconds(1)),
            .queued(deadline: start + .seconds(121))
        )
        XCTAssertEqual(queue.shownCount, 2)

        let resolution = queue.resolve(key: "a", approved: true, now: start + .seconds(2))
        XCTAssertEqual(resolution.removed.map(\.key), ["a"])
        XCTAssertEqual(resolution.removed.first?.waiters.map(\.waiter), [1])
        XCTAssertEqual(resolution.promoted.map(\.key), ["c"])
        XCTAssertEqual(queue.shownCount, 2)
    }

    func testCoalescesRequestsWithSameKey() {
        var queue = Queue(policy: policy)
        XCTAssertEqual(enqueue(&queue, key: "a", waiter: 1), .show(deadline: start + .seconds(120)))
        XCTAssertEqual(enqueue(&queue, key: "a", waiter: 2), .coalesced)
        XCTAssertEqual(queue.entries.count, 1)

        let resolution = queue.resolve(key: "a", approved: false, now: start)
        XCTAssertEqual(resolution.removed.first?.waiters.map(\.waiter), [1, 2])
    }

    func testQueuedRetrySharesOneDialogAndKeepsTheOriginalDeadline() {
        var queue = Queue(policy: ApprovalPolicy(maximumOpenDialogs: 1))
        _ = enqueue(&queue, key: "a", waiter: 1)
        let deadline = start + queue.policy.expiry
        XCTAssertEqual(enqueue(&queue, key: "b", waiter: 2), .queued(deadline: deadline))
        XCTAssertEqual(enqueue(&queue, key: "b", waiter: 3, after: .seconds(30)), .coalesced)

        // The first connection closes while its replacement is still waiting.
        XCTAssertTrue(queue.cancel(id: 2).resolution.removed.isEmpty)
        let promoted = queue.resolve(key: "a", approved: false, now: start + .seconds(31)).promoted
        XCTAssertEqual(promoted.map(\.key), ["b"])
        XCTAssertEqual(promoted.first?.waiters.map(\.waiter), [3])
        XCTAssertEqual(promoted.first?.deadline, deadline)
        XCTAssertEqual(queue.expire(now: deadline).removed.map(\.key), ["b"])
        XCTAssertTrue(queue.entries.isEmpty)
    }

    func testRejectsConnectionsBeyondWaitingLimit() {
        var queue = Queue(policy: policy)
        _ = enqueue(&queue, key: "a", waiter: 1)
        _ = enqueue(&queue, key: "a", waiter: 2)
        _ = enqueue(&queue, key: "b", waiter: 3)
        XCTAssertEqual(queue.waitingCount, 3)

        XCTAssertEqual(enqueue(&queue, key: "a", waiter: 4), .rejected(.tooManyWaiting))
        XCTAssertEqual(enqueue(&queue, key: "c", waiter: 5), .rejected(.tooManyWaiting))
        XCTAssertEqual(queue.waitingCount, 3)
    }

    // MARK: - Cooldown

    func testDenialStartsCooldown() {
        var queue = Queue(policy: policy)
        _ = enqueue(&queue, key: "connection:1", cooldownKey: "credential:a", waiter: 1)
        _ = queue.resolve(key: "connection:1", approved: false, now: start)

        XCTAssertEqual(
            enqueue(&queue, key: "connection:2", cooldownKey: "credential:a", waiter: 2, after: .seconds(29)),
            .rejected(.coolingDown)
        )
        XCTAssertEqual(
            enqueue(&queue, key: "connection:3", cooldownKey: "credential:b", waiter: 3, after: .seconds(29)),
            .show(deadline: start + .seconds(149))
        )
        XCTAssertEqual(
            enqueue(&queue, key: "connection:4", cooldownKey: "credential:a", waiter: 4, after: .seconds(30)),
            .show(deadline: start + .seconds(150))
        )
    }

    func testRequestWithoutCooldownKeyHasNoCooldown() {
        var queue = Queue(policy: policy)
        for (offset, waiter) in [(Duration.zero, 1), (.seconds(1), 2)] {
            XCTAssertEqual(
                queue.enqueue(
                    key: "connection:\(waiter)",
                    cooldownKey: nil,
                    request: "connection:\(waiter)",
                    id: waiter,
                    waiter: waiter,
                    now: start.advanced(by: offset)
                ),
                .show(deadline: start + offset + .seconds(120))
            )
            _ = queue.resolve(key: "connection:\(waiter)", approved: false, now: start.advanced(by: offset))
        }

        _ = enqueue(&queue, key: "connection:3", waiter: 3, after: .seconds(2))
        _ = queue.expire(now: start + .seconds(122))
        XCTAssertEqual(
            enqueue(&queue, key: "connection:3", waiter: 4, after: .seconds(123)),
            .rejected(.coolingDown),
            "A request with a cooldown key still cools down after it expires"
        )
    }

    func testApprovalDoesNotStartCooldown() {
        var queue = Queue(policy: policy)
        _ = enqueue(&queue, key: "a", waiter: 1)
        _ = queue.resolve(key: "a", approved: true, now: start)

        XCTAssertEqual(enqueue(&queue, key: "a", waiter: 2), .show(deadline: start + .seconds(120)))
    }

    // MARK: - Expiry

    func testExpiryDeniesOpenAndQueuedRequests() {
        var queue = Queue(policy: ApprovalPolicy(maximumOpenDialogs: 1, expiry: .seconds(120)))
        _ = enqueue(&queue, key: "a", waiter: 1)
        XCTAssertEqual(
            enqueue(&queue, key: "b", waiter: 2, after: .seconds(60)),
            .queued(deadline: start + .seconds(180))
        )

        XCTAssertTrue(queue.expire(now: start + .seconds(119)).removed.isEmpty)

        let first = queue.expire(now: start + .seconds(120))
        XCTAssertEqual(first.removed.map(\.key), ["a"])
        XCTAssertEqual(first.promoted.map(\.key), ["b"])

        // An expired request counts as a denial.
        XCTAssertEqual(enqueue(&queue, key: "a", waiter: 3, after: .seconds(121)), .rejected(.coolingDown))

        let second = queue.expire(now: start + .seconds(180))
        XCTAssertEqual(second.removed.map(\.key), ["b"])
        XCTAssertTrue(queue.entries.isEmpty)

        // A decision on an expired dialog has nothing left to resolve.
        XCTAssertTrue(queue.resolve(key: "b", approved: true, now: start + .seconds(181)).removed.isEmpty)
    }

    // MARK: - Cancellation

    func testCancelRemovesWaiterAndEmptyRequest() {
        var queue = Queue(policy: ApprovalPolicy(maximumOpenDialogs: 1))
        _ = enqueue(&queue, key: "a", waiter: 1)
        _ = enqueue(&queue, key: "a", waiter: 2)
        _ = enqueue(&queue, key: "b", waiter: 3)

        let first = queue.cancel(id: 1)
        XCTAssertEqual(first.waiter, 1)
        XCTAssertTrue(first.resolution.removed.isEmpty)

        let second = queue.cancel(id: 2)
        XCTAssertEqual(second.waiter, 2)
        XCTAssertEqual(second.resolution.removed.map(\.key), ["a"])
        XCTAssertEqual(second.resolution.promoted.map(\.key), ["b"])

        XCTAssertNil(queue.cancel(id: 2).waiter)

        // A closed connection isn't a denial.
        XCTAssertEqual(enqueue(&queue, key: "a", waiter: 4), .queued(deadline: start + .seconds(120)))
    }
}

final class SessionProgressTests: XCTestCase {
    func testHandshakeIsRequiredForRefresh() {
        var session = SessionProgress()
        XCTAssertEqual(session.health(comparedWith: ["one"]), .initializing)
        XCTAssertFalse(session.beginRefresh(comparedWith: ["one"]))
        session.initialized = true
        XCTAssertEqual(session.health(comparedWith: ["one"]), .awaitingList)
        XCTAssertTrue(session.beginRefresh(comparedWith: ["one"]))
        XCTAssertEqual(session.health(comparedWith: ["one"]), .awaitingList)
    }

    func testEqualCountsCanHideDifferentTools() {
        var session = SessionProgress(initialized: true, listed: ["old", "kept"])
        let current: Set<String> = ["new", "kept"]
        XCTAssertEqual(session.health(comparedWith: current), .stale)
        XCTAssertTrue(session.beginRefresh(comparedWith: current))
        XCTAssertFalse(session.beginRefresh(comparedWith: current))
        XCTAssertEqual(session.health(comparedWith: current), .stale)
        session.recordListing(current)
        XCTAssertFalse(session.requestedRefresh)
        XCTAssertEqual(session.health(comparedWith: current), .listed(2))
        XCTAssertFalse(session.beginRefresh(comparedWith: current))
        XCTAssertTrue(session.beginRefresh(comparedWith: ["another"]))
    }

    func testUnavailableServerAndEmptyCatalogDoNotTriggerRefresh() {
        var session = SessionProgress(initialized: true, listed: [])
        XCTAssertFalse(session.beginRefresh(comparedWith: nil))
        XCTAssertFalse(session.beginRefresh(comparedWith: []))
        XCTAssertEqual(session.health(comparedWith: []), .empty)
        XCTAssertTrue(session.beginRefresh(comparedWith: ["one"]))
    }

    func testRepeatedListingMustActuallyMatch() {
        var session = SessionProgress(initialized: true, listed: ["one"])
        XCTAssertTrue(session.beginRefresh(comparedWith: ["two"]))
        session.recordListing(["one"])
        XCTAssertEqual(session.health(comparedWith: ["two"]), .stale)
        XCTAssertEqual(session.health(comparedWith: ["one"]), .listed(1))
    }
}
