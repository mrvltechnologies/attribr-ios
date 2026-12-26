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
        NSUbiquitousKeyValueStore.default.removeObject(forKey: DeviceIdentifier.kvKey)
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
