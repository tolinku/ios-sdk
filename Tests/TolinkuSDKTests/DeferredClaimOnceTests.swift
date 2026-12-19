import XCTest
@testable import TolinkuSDK

/// `claimDeferredLink` exists on iOS for the bookkeeping rather than for the
/// install referrer, which has no iOS equivalent.
///
/// A claim is consumed the first time it succeeds, so an app calling
/// `claimBySignals` on every launch asks again after the answer is already
/// spent, and each of those is recorded as a miss. The match rate in the
/// dashboard then falls towards zero while the integration is working, which is
/// close to impossible to diagnose from outside.
final class DeferredClaimOnceTests: XCTestCase {

    private var session: URLSession!
    private var client: Client!
    private var deferred: DeferredDeepLink!

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
        UserDefaults.standard.removeObject(forKey: DeferredDeepLink.claimedKey)
        session = makeMockSession()
        client = Client(apiKey: "tolk_pub_test", baseURL: "https://api.example.com", session: session)
        deferred = DeferredDeepLink(client: client)
    }

    override func tearDown() {
        MockURLProtocol.reset()
        UserDefaults.standard.removeObject(forKey: DeferredDeepLink.claimedKey)
        super.tearDown()
    }

    // MARK: - Helpers

    private func respond(status: Int, body: String = "{}") {
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, body.data(using: .utf8)!)
        }
    }

    private var linkJSON: String {
        """
        {"deep_link_path": "/product/42", "appspace_id": "app123"}
        """
    }

    // MARK: - Claiming once

    func testClaimsOnceAndDoesNotAskAgain() async throws {
        respond(status: 200, body: linkJSON)

        let first = try await deferred.claimDeferredLink(appspaceId: "app123")
        XCTAssertEqual(first?.deepLinkPath, "/product/42")

        let second = try await deferred.claimDeferredLink(appspaceId: "app123")
        XCTAssertNil(second, "A second call should return nil without asking again")
        XCTAssertEqual(MockURLProtocol.requestLog.count, 1)
    }

    func testRemembersANotFoundBecauseNothingWaitingIsARealAnswer() async throws {
        respond(status: 404, body: "{\"error\":\"not found\"}")

        let first = try await deferred.claimDeferredLink(appspaceId: "app123")
        XCTAssertNil(first)

        _ = try await deferred.claimDeferredLink(appspaceId: "app123")
        XCTAssertEqual(MockURLProtocol.requestLog.count, 1)
    }

    func testDoesNotSpendTheAttemptWhenTheRequestFails() async throws {
        // A server error is not an answer. Burning the install's one chance on
        // it is worse than one extra request on the next launch.
        respond(status: 500, body: "{\"error\":\"boom\"}")

        do {
            _ = try await deferred.claimDeferredLink(appspaceId: "app123")
            XCTFail("Expected the error to surface rather than be swallowed")
        } catch {
            // Expected.
        }

        respond(status: 200, body: linkJSON)
        let retried = try await deferred.claimDeferredLink(appspaceId: "app123")
        XCTAssertEqual(retried?.deepLinkPath, "/product/42", "The next launch must be free to try again")
    }

    func testForceClaimsAgain() async throws {
        respond(status: 200, body: linkJSON)

        _ = try await deferred.claimDeferredLink(appspaceId: "app123")
        let forced = try await deferred.claimDeferredLink(appspaceId: "app123", force: true)

        XCTAssertEqual(forced?.deepLinkPath, "/product/42")
        XCTAssertEqual(MockURLProtocol.requestLog.count, 2)
    }

    func testTreatsABlankAppspaceIdAsLeftOut() async throws {
        // A blank id used to be refused. The key names the Appspace now, so an
        // unset configuration value claims with the key's Appspace instead.
        respond(status: 200, body: linkJSON)

        let link = try await deferred.claimDeferredLink(appspaceId: "   ")

        XCTAssertEqual(link?.deepLinkPath, "/product/42")
        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        let body = try XCTUnwrap(sentJSON(request))
        XCTAssertNil(body["appspace_id"])
    }

    // MARK: - The key instead of the Appspace ID

    func testClaimDeferredLinkWithoutAnIdSendsTheKeyAndNoAppspaceId() async throws {
        respond(status: 200, body: linkJSON)

        let link = try await deferred.claimDeferredLink()

        XCTAssertEqual(link?.deepLinkPath, "/product/42")
        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        XCTAssertEqual(request.url?.path, "/v1/api/deferred/claim-by-signals")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "tolk_pub_test")
        let body = try XCTUnwrap(sentJSON(request))
        XCTAssertNil(body["appspace_id"], "appspace_id must be left out when it isn't given")
        XCTAssertNotNil(body["timezone"], "the signals are still sent")
    }

    func testClaimBySignalsWithoutAnIdSendsTheKeyAndNoAppspaceId() async throws {
        respond(status: 200, body: linkJSON)

        _ = try await deferred.claimBySignals()

        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "tolk_pub_test")
        let body = try XCTUnwrap(sentJSON(request))
        XCTAssertNil(body["appspace_id"])
    }

    func testAnIdThatIsPassedIsStillSentAlongsideTheKey() async throws {
        // Existing callers keep sending what they sent before, plus the key.
        respond(status: 200, body: linkJSON)

        _ = try await deferred.claimBySignals(appspaceId: "app123")

        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "tolk_pub_test")
        XCTAssertEqual(sentJSON(request)?["appspace_id"] as? String, "app123")
    }

    func testClaimByTokenSendsTheKey() async throws {
        respond(status: 200, body: linkJSON)

        _ = try await deferred.claimByToken("tok_1")

        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        XCTAssertEqual(request.url?.path, "/v1/api/deferred/claim")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "tolk_pub_test")
        XCTAssertFalse(request.url?.query?.contains("appspace_id") ?? false)
    }

    func testAMismatchedIdIsNotRecordedAsAnAttempt() async throws {
        // The server answers 403 when the id and the key's Appspace differ.
        // That is a mistake to fix, not an answer, so the next launch may ask.
        respond(status: 403, body: "{\"error\":\"appspace_id does not match the key\"}")

        do {
            _ = try await deferred.claimDeferredLink(appspaceId: "other")
            XCTFail("Expected the 403 to surface")
        } catch TolinkuError.httpError(let statusCode, _, _) {
            XCTAssertEqual(statusCode, 403)
        }

        respond(status: 200, body: linkJSON)
        let retried = try await deferred.claimDeferredLink()
        XCTAssertEqual(retried?.deepLinkPath, "/product/42")
    }

    func testClaimBySignalsStillAsksEveryTime() async throws {
        // The older call is unchanged: calling it once is the caller's job.
        respond(status: 200, body: linkJSON)

        _ = try await deferred.claimBySignals(appspaceId: "app123")
        _ = try await deferred.claimBySignals(appspaceId: "app123")

        XCTAssertEqual(MockURLProtocol.requestLog.count, 2)
    }
}
