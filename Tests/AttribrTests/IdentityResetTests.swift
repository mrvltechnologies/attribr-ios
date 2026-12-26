import XCTest
@testable import Attribr

/// In-memory nonce store, so these tests never touch the Keychain.
final class MemoryNonce: IdentityNonceStoring, @unchecked Sendable {
    struct Locked: Error {}
    var value: String?
    var failsToStore = false
    var isLocked = false
    func current() throws -> String? {
        if isLocked { throw Locked() }
        return value
    }
    func replace(with value: String) -> Bool {
        if failsToStore { return false }
        self.value = value
        return true
    }
}

/// Identifier reset, honest currency labels and the bundled privacy manifest.
final class IdentityResetTests: XCTestCase {
    override func setUp() {
        super.setUp()
        clearState()
    }

    override func tearDown() {
        clearState()
        super.tearDown()
    }

    private func clearState() {
        NSUbiquitousKeyValueStore.default.removeObject(forKey: DeviceIdentifier.kvKey)
        UserDefaults.standard.removeObject(forKey: DeviceIdentifier.rotationPendingKey)
    }

    // Identifier reset

    func testRotateGivesANewStableHashThatSurvivesARelaunch() {
        let nonce = MemoryNonce()
        let device = DeviceIdentifier(idfvProvider: { "idfv" }, nonce: nonce)
        let before = device.hash()
        XCTAssertEqual(before, DeviceIdentifier.computeHash(idfv: "idfv"), "nobody has reset: identity unchanged")
        XCTAssertTrue(device.rotate())
        let after = device.hash()
        XCTAssertNotEqual(before, after)
        NSUbiquitousKeyValueStore.default.removeObject(forKey: DeviceIdentifier.kvKey)
        XCTAssertEqual(DeviceIdentifier(idfvProvider: { "idfv" }, nonce: nonce).hash(), after)
    }

    func testFailedRotateReportsFailureAndKeepsTheOldHash() {
        let nonce = MemoryNonce()
        nonce.failsToStore = true
        let device = DeviceIdentifier(idfvProvider: { "idfv" }, nonce: nonce)
        let before = device.hash()
        XCTAssertFalse(device.rotate())
        XCTAssertEqual(device.hash(), before)
    }

    func testUnreadableNonceNeverFallsBackToThePreResetHash() {
        let nonce = MemoryNonce()
        nonce.isLocked = true
        let device = DeviceIdentifier(idfvProvider: { "idfv" }, nonce: nonce)
        XCTAssertNotEqual(device.hash(), DeviceIdentifier.computeHash(idfv: "idfv"))
    }

    // Deletion

    @MainActor
    private func delete(using device: DeviceIdentifier) async -> (confirmed: Bool, sentHashes: [String]) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HoldingURLProtocol.self]
        HoldingURLProtocol.reset()
        Attribr.initializeForTesting(apiKey: "attr_test_key", session: URLSession(configuration: configuration), deviceId: device)
        defer { HoldingURLProtocol.reset(); Attribr.resetForTesting() }
        let confirmed = await withCheckedContinuation { done in Attribr.deleteAllData { done.resume(returning: $0) } }
        let hashes = HoldingURLProtocol.requests.compactMap { request -> String? in
            guard let stream = request.httpBodyStream else { return nil }
            stream.open(); defer { stream.close() }
            let body = try? JSONSerialization.jsonObject(with: stream) as? [String: Any]
            return body?["device_hash"] as? String
        }
        XCTAssertEqual(hashes.count, HoldingURLProtocol.requests.count, "every request must carry a readable hash")
        return (confirmed, hashes)
    }

    @MainActor
    func testDeletionWithAnUnreadableHashSendsAndClearsNothing() async {
        let nonce = MemoryNonce()
        nonce.value = "after an earlier reset"
        nonce.isLocked = true
        let device = DeviceIdentifier(idfvProvider: { "idfv" }, nonce: nonce)
        let install = InstallInstance.hashHex()
        UserDefaults.standard.set(1.0, forKey: "attribr.lastSeenAt")
        defer { UserDefaults.standard.removeObject(forKey: "attribr.lastSeenAt") }

        let locked = await delete(using: device)
        XCTAssertFalse(locked.confirmed)
        XCTAssertEqual(locked.sentHashes, [])
        XCTAssertEqual(InstallInstance.hashHex(), install)
        XCTAssertEqual(nonce.value, "after an earlier reset")
        XCTAssertNotNil(UserDefaults.standard.object(forKey: "attribr.lastSeenAt"))

        nonce.isLocked = false
        let real = DeviceIdentifier.computeHash(idfv: "idfv", nonce: "after an earlier reset")
        let unlocked = await delete(using: device)
        XCTAssertTrue(unlocked.confirmed)
        XCTAssertEqual(unlocked.sentHashes, [real], "the retry must name the real record")
        XCTAssertNotEqual(device.hash(), real)
    }

    @MainActor
    func testDeletionWithoutAVendorIdentifierSendsNothing() async {
        let result = await delete(using: DeviceIdentifier(idfvProvider: { nil }, nonce: MemoryNonce()))
        XCTAssertFalse(result.confirmed)
        XCTAssertEqual(result.sentHashes, [])
    }

    @MainActor
    func testADeletedHashIsNeverUsedAgainWhenTheNewOneCannotBeStored() async {
        let nonce = MemoryNonce()
        nonce.failsToStore = true
        let device = DeviceIdentifier(idfvProvider: { "idfv" }, nonce: nonce)
        let old = device.hash()
        let result = await delete(using: device)
        XCTAssertTrue(result.confirmed, "the server did delete the record")
        XCTAssertEqual(result.sentHashes, [old])

        // Also after a relaunch.
        let relaunched = DeviceIdentifier(idfvProvider: { "idfv" }, nonce: nonce)
        XCTAssertNil(relaunched.stableHash())
        XCTAssertNotEqual(relaunched.hash(), old)

        nonce.failsToStore = false
        let new = relaunched.stableHash()
        XCTAssertNotNil(new)
        XCTAssertNotEqual(new, old)
        XCTAssertEqual(relaunched.stableHash(), new)
    }

    // Currency labels

    @MainActor
    func testOnlyDollarAmountsAreLabelledDollars() {
        func body(_ currency: String?, _ revenue: Double?) -> [String: Any] {
            Attribr.subscriptionBody(productId: "p", eventType: "renewal", revenue: revenue, currency: currency,
                                     originalTransactionId: "1", store: "apple", environment: "sandbox")
        }
        let euros = body("EUR", 3.49)
        XCTAssertNil(euros["revenue_usd"])
        XCTAssertEqual(euros["revenue"] as? Double, 3.49)
        XCTAssertEqual(euros["currency"] as? String, "EUR")
        XCTAssertEqual(euros["environment"] as? String, "sandbox")
        XCTAssertEqual(body("USD", 2.99)["revenue_usd"] as? Double, 2.99)
        XCTAssertNil(body(nil, 2.99)["revenue"], "an amount without a currency means nothing")
    }

    // Privacy manifest

    func testPrivacyManifestIsBundled() {
        XCTAssertNotNil(Bundle.module.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
    }

    // Transport

    func testPlainHTTPIsRefused() async {
        let client = NetworkClient(apiKey: "attr_test_key", config: AttribrConfiguration(), logger: AttribrLogger(enabled: false))
        guard case .failure(.insecureTransport) = await client.post(path: "http://example.com/x", body: Data()) else {
            return XCTFail("plain HTTP must be refused before anything is sent")
        }
    }
}
