import XCTest
@testable import TolinkuSDK

/// Tolinku Stamp: reading the code out of a paste, and claiming with it.
///
/// The paste is whatever the person had copied, so the reading has to refuse
/// anything that is not our link, and a miss must leave the signal claim free
/// to run.
final class StampTests: XCTestCase {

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

    private func respond(status: Int, body: String = "{}") {
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (response, body.data(using: .utf8)!)
        }
    }

    private func sentBody(_ request: URLRequest) -> [String: String]? {
        guard let data = request.httpBody ?? request.httpBodyStream.map({ stream -> Data in
                  stream.open()
                  var data = Data()
                  let size = 1024
                  let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
                  defer { buffer.deallocate(); stream.close() }
                  while stream.hasBytesAvailable {
                      let read = stream.read(buffer, maxLength: size)
                      if read <= 0 { break }
                      data.append(buffer, count: read)
                  }
                  return data
              })
        else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }

    private let linkJSON = """
    {"deep_link_path": "/recipe/8812", "appspace_id": "app123"}
    """

    // MARK: - Reading the paste

    func testFindsTheCodeInACopiedLink() {
        XCTAssertEqual(Stamp.code(in: "https://go.pantry.app/recipe/8812?tolk_s=clicktoken123456"), "clicktoken123456")
        XCTAssertEqual(Stamp.code(in: "  https://go.pantry.app/install?tolk_s=bannerbannerbanner0001\n"), "bannerbannerbanner0001")
    }

    func testRefusesAnythingThatIsNotOurLink() {
        XCTAssertNil(Stamp.code(in: "clicktoken123456"), "a bare code is not a link anyone copied from us")
        XCTAssertNil(Stamp.code(in: "https://example.com/page"))
        XCTAssertNil(Stamp.code(in: "https://go.pantry.app/r?tolk_s=short"))
        XCTAssertNil(Stamp.code(in: "https://go.pantry.app/r?tolk_s=has%20a%20space%20in%20it"))
        XCTAssertNil(Stamp.code(in: "javascript:alert(1)//?tolk_s=clicktoken123456"))
        XCTAssertNil(Stamp.code(in: "Remember to buy milk"))
    }

    // MARK: - Claiming

    func testClaimsByTheCodeAndRemembersTheAttempt() async throws {
        respond(status: 200, body: linkJSON)

        let link = try await deferred.stamp.claim(
            pasted: "https://go.pantry.app/recipe/8812?tolk_s=clicktoken123456",
            appspaceId: "app123",
            clearClipboard: false
        )
        XCTAssertEqual(link?.deepLinkPath, "/recipe/8812")

        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/api/deferred/claim-by-stamp")
        XCTAssertEqual(sentBody(request), ["code": "clicktoken123456", "appspace_id": "app123", "platform": "ios"])

        // Matched, so the signal claim does not ask again.
        let again = try await deferred.claimDeferredLink(appspaceId: "app123")
        XCTAssertNil(again)
        XCTAssertEqual(MockURLProtocol.requestLog.count, 1)
    }

    func testClaimsWithTheKeyAndNoAppspaceId() async throws {
        respond(status: 200, body: linkJSON)

        let link = try await deferred.stamp.claim(
            pasted: "https://go.pantry.app/recipe/8812?tolk_s=clicktoken123456",
            clearClipboard: false
        )
        XCTAssertEqual(link?.deepLinkPath, "/recipe/8812")

        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "tolk_pub_test")
        XCTAssertEqual(sentBody(request), ["code": "clicktoken123456", "platform": "ios"])
    }

    func testABlankAppspaceIdIsLeftOut() async throws {
        respond(status: 200, body: linkJSON)
        _ = try await deferred.stamp.claim(code: "clicktoken123456", appspaceId: "  ")
        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        XCTAssertEqual(sentBody(request), ["code": "clicktoken123456", "platform": "ios"])
    }

    func testAMissLeavesTheSignalClaimFreeToRun() async throws {
        respond(status: 404, body: "{\"error\":\"No matching deferred link found\"}")
        let link = try await deferred.stamp.claim(code: "clicktoken123456", appspaceId: "app123")
        XCTAssertNil(link)

        respond(status: 200, body: linkJSON)
        let fallback = try await deferred.claimDeferredLink(appspaceId: "app123")
        XCTAssertEqual(fallback?.deepLinkPath, "/recipe/8812")
    }

    func testAPasteWithNoCodeSendsNothing() async throws {
        respond(status: 200, body: linkJSON)
        let link = try await deferred.stamp.claim(pasted: "Remember to buy milk", appspaceId: "app123", clearClipboard: false)
        XCTAssertNil(link)
        XCTAssertTrue(MockURLProtocol.requestLog.isEmpty)
    }

    func testAServerErrorIsThrownAndNotRemembered() async throws {
        respond(status: 500, body: "{\"error\":\"boom\"}")
        do {
            _ = try await deferred.stamp.claim(code: "clicktoken123456", appspaceId: "app123")
            XCTFail("expected a throw")
        } catch {}
        XCTAssertNil(UserDefaults.standard.string(forKey: DeferredDeepLink.claimedKey))
    }

    func testIsNotWorthShowingOnceAClaimWasMade() async throws {
        respond(status: 404)
        _ = try await deferred.claimDeferredLink(appspaceId: "app123")
        let available = await deferred.stamp.isLikelyAvailable()
        XCTAssertFalse(available)
    }
}
