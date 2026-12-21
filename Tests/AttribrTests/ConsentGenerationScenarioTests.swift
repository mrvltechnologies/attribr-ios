import Foundation
import XCTest
@testable import Attribr

/// Audit A11 scenario coverage (controlled transport, no real network): consent GENERATION binding of the
/// queue drain, successive sends across a withdrawal, in-flight failure after withdrawal, process restart with
/// persisted state, and erasure after withdrawal. Requests are observed at the URLSession boundary via
/// `HoldingURLProtocol`. Synthetic payloads only. These are simulator-free macOS unit tests, NOT device QA.
@MainActor
final class ConsentGenerationScenarioTests: XCTestCase {
    private let consentKey = "com.mrvltechnologies.attribr.consent"
    private let queueKey = "com.mrvltechnologies.attribr.queue"

    override func setUp() {
        super.setUp()
        Attribr.resetForTesting()
        UserDefaults.standard.removeObject(forKey: consentKey)
        UserDefaults.standard.removeObject(forKey: queueKey)
        HoldingURLProtocol.reset()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [HoldingURLProtocol.self]
        Attribr.initializeForTesting(apiKey: "attr_test_key", session: URLSession(configuration: cfg))
    }

    override func tearDown() {
        HoldingURLProtocol.reset()
        Attribr.resetForTesting()
        UserDefaults.standard.removeObject(forKey: consentKey)
        UserDefaults.standard.removeObject(forKey: queueKey)
        super.tearDown()
    }

    /// (Re)start the SDK against the SAME persisted UserDefaults — i.e. a process relaunch.
    private func boot() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [HoldingURLProtocol.self]
        Attribr.initializeForTesting(apiKey: "attr_test_key", session: URLSession(configuration: cfg))
    }

    private func relaunch() {
        Attribr.resetForTesting()
        HoldingURLProtocol.reset()
        boot()
    }

    private func park(_ n: Int, tag: String = "p") {
        for i in 0..<n { Attribr.enqueueRevenueDiscovery(Data("{\"\(tag)\":\(i)}".utf8), attempts: 0) }
    }

    private func until(_ timeout: TimeInterval = 3, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    private func pause(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

    private func count(suffix: String) -> Int {
        HoldingURLProtocol.requests.filter { $0.url?.path.hasSuffix(suffix) == true || $0.url?.absoluteString.hasSuffix(suffix) == true }.count
    }

    // MARK: suspend -> withdraw -> regrant -> resume

    /// The drain suspended on request #1 holds a snapshot of 4 items. Withdrawal purges storage; regrant happens
    /// BEFORE the drain resumes. The resumed drain must not send items 2..4 (old generation).
    func test_suspendedDrain_withdrawThenRegrant_doesNotSendStaleSnapshotItems() async {
        park(4)
        HoldingURLProtocol.holdFirst = true
        Attribr.setConsent(.granted)
        await until { HoldingURLProtocol.requests.count >= 1 }
        Attribr.setConsent(.revoked)
        Attribr.setConsent(.granted)
        HoldingURLProtocol.releaseHeld()
        await pause(500)
        XCTAssertEqual(HoldingURLProtocol.requests.count, 1, "only the request already on the wire may exist")
        XCTAssertEqual(Attribr.queuedEventCount, 0)
    }

    /// Liveness: the regrant's own flush is coalesced away while the stale drain is still marked in flight.
    /// Work parked under the NEW grant must still be drained once the stale drain gives up — not stranded until
    /// the next app launch.
    func test_suspendedDrain_newGrantQueueIsStillFlushedAfterStaleDrainAborts() async {
        park(3, tag: "old")
        HoldingURLProtocol.holdFirst = true
        Attribr.setConsent(.granted)
        await until { HoldingURLProtocol.requests.count >= 1 }
        Attribr.setConsent(.revoked)
        Attribr.setConsent(.granted)                  // its flush is coalesced (stale drain still in flight)
        park(2, tag: "new")                           // legitimately parked under the new grant
        HoldingURLProtocol.holdFirst = false          // hold only the first request; later ones pass straight through
        HoldingURLProtocol.releaseHeld()
        await until(2) { HoldingURLProtocol.requests.count >= 3 }
        XCTAssertEqual(HoldingURLProtocol.requests.count, 3, "1 stale in-flight + 2 new-grant items; no old items")
        XCTAssertEqual(Attribr.queuedEventCount, 0, "new-grant items must be delivered, not stranded")
    }

    // MARK: in-flight failure after withdrawal

    func test_inFlightQueueFailureAfterWithdrawal_isNotRequeued_andNotRetried() async {
        park(3)
        HoldingURLProtocol.holdFirst = true
        Attribr.setConsent(.granted)
        await until { HoldingURLProtocol.requests.count >= 1 }
        Attribr.setConsent(.revoked)
        HoldingURLProtocol.releaseHeldWith(500)
        await pause(1_500)                            // longer than the first back-off (1 s)
        XCTAssertEqual(HoldingURLProtocol.requests.count, 1, "failed in-flight request must not be retried after withdrawal")
        XCTAssertEqual(Attribr.queuedEventCount, 0, "failed in-flight request must not requeue its item")
    }

    func test_inFlightQueueFailureAfterWithdrawalAndRegrant_isNotRequeued() async {
        park(1)
        HoldingURLProtocol.holdFirst = true
        Attribr.setConsent(.granted)
        await until { HoldingURLProtocol.requests.count >= 1 }
        Attribr.setConsent(.revoked)
        Attribr.setConsent(.granted)
        HoldingURLProtocol.releaseHeldWith(500)
        await pause(1_500)
        XCTAssertEqual(HoldingURLProtocol.requests.count, 1)
        XCTAssertEqual(Attribr.queuedEventCount, 0)
    }

    // MARK: every retry attempt re-checks consent (queue flush path)

    func test_flushBackoffRetry_isBlockedByWithdrawalDuringBackoff() async {
        park(1)
        HoldingURLProtocol.statusCode = 503
        Attribr.setConsent(.granted)
        await until { HoldingURLProtocol.requests.count >= 1 }
        Attribr.setConsent(.revoked)                  // during the 1 s back-off
        await pause(1_500)
        XCTAssertEqual(HoldingURLProtocol.requests.count, 1)
        XCTAssertEqual(Attribr.queuedEventCount, 0)
    }

    // MARK: successive sends with withdrawal between them

    func test_withdrawalBetweenSuccessiveSends() async {
        Attribr.setConsent(.granted)
        await pause(100)
        HoldingURLProtocol.reset()
        Attribr.trackEvent(name: "a", metadata: [:])
        await until { self.count(suffix: "attribr-track") >= 1 }
        XCTAssertEqual(count(suffix: "attribr-track"), 1, "send A while granted")
        Attribr.setConsent(.revoked)
        Attribr.trackEvent(name: "b", metadata: [:])             // after withdrawal: dropped
        await pause(300)
        XCTAssertEqual(count(suffix: "attribr-track"), 1, "send B after withdrawal must not leave the device")
        XCTAssertEqual(Attribr.queuedEventCount, 0, "B must not be parked for a later grant")
        Attribr.setConsent(.granted)
        await pause(300)
        XCTAssertEqual(count(suffix: "attribr-track"), 1, "regrant must not replay B")
        Attribr.trackEvent(name: "c", metadata: [:])
        await until { self.count(suffix: "attribr-track") >= 2 }
        XCTAssertEqual(count(suffix: "attribr-track"), 2, "C under the new grant is delivered")
    }

    // MARK: process restart / persisted state

    func test_relaunch_afterWithdrawal_backlogStaysPurged_andLaunchSendsNothing() async {
        park(3)                                       // parked under .unknown, persisted
        XCTAssertEqual(Attribr.queuedEventCount, 3)
        relaunch()
        XCTAssertEqual(Attribr.queuedEventCount, 3, "unknown-consent backlog survives a relaunch (nothing sent)")
        XCTAssertEqual(HoldingURLProtocol.requests.count, 0)
        Attribr.setConsent(.revoked)                  // user declines
        relaunch()
        XCTAssertEqual(Attribr.consentState, .revoked)
        XCTAssertEqual(Attribr.queuedEventCount, 0, "purge is persisted")
        Attribr.trackLaunch()
        await pause(300)
        XCTAssertEqual(HoldingURLProtocol.requests.count, 0)
        Attribr.setConsent(.granted)                  // regrant after relaunch
        await pause(300)
        XCTAssertEqual(HoldingURLProtocol.requests.count, 0, "old backlog is never revived by a post-restart regrant")
    }

    func test_relaunch_midFlushWithdrawal_persistedQueueIsEmpty() async {
        park(3)
        HoldingURLProtocol.holdFirst = true
        Attribr.setConsent(.granted)
        await until { HoldingURLProtocol.requests.count >= 1 }
        Attribr.setConsent(.revoked)
        relaunch()                                    // process dies with a request in flight
        XCTAssertEqual(Attribr.queuedEventCount, 0)
        Attribr.setConsent(.granted)
        await pause(300)
        XCTAssertEqual(HoldingURLProtocol.requests.count, 0)
    }

    // MARK: erasure after withdrawal

    func test_erasureStillDelivered_afterWithdrawal_evenWithStaleDrainHeld() async {
        park(3)
        HoldingURLProtocol.holdFirst = true
        Attribr.setConsent(.granted)
        await until { HoldingURLProtocol.requests.count >= 1 }
        Attribr.setConsent(.revoked)
        let done = expectation(description: "delete completion")
        nonisolated(unsafe) var ok = false
        Attribr.deleteAllData { success in ok = success; done.fulfill() }
        await fulfillment(of: [done], timeout: 3)
        XCTAssertTrue(ok, "erasure must succeed after withdrawal")
        XCTAssertEqual(count(suffix: "attribr-delete-user-data"), 1)
        HoldingURLProtocol.releaseHeld()
        await pause(300)
        XCTAssertEqual(HoldingURLProtocol.requests.count, 2, "1 in-flight analytics + 1 erasure, nothing else")
    }

    func test_erasureStillDelivered_afterWithdrawalAndRegrantAndRelaunch() async {
        Attribr.setConsent(.granted)
        Attribr.setConsent(.revoked)
        relaunch()
        let done = expectation(description: "delete completion")
        nonisolated(unsafe) var ok = false
        Attribr.deleteAllData { success in ok = success; done.fulfill() }
        await fulfillment(of: [done], timeout: 3)
        XCTAssertTrue(ok)
        XCTAssertEqual(count(suffix: "attribr-delete-user-data"), 1)
    }
}
