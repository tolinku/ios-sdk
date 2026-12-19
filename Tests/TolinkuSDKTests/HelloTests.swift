import XCTest
@testable import TolinkuSDK

/// The check-in after `configure`: who it is sent to and when, that it never
/// throws or retries, and the one line it logs in debug builds.
///
/// `Hello.send` takes `debug` as a parameter, so both the release and the debug
/// behaviour are tested here whatever configuration the tests are built in.
final class HelloTests: XCTestCase {

    private var client: Client!
    private var lines: LineBox!

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
        UserDefaults.standard.removeObject(forKey: Hello.lastSentAppVersionKey)
        client = Client(apiKey: "tolk_pub_test", baseURL: "https://api.example.com", session: makeMockSession())
        lines = LineBox()
    }

    override func tearDown() async throws {
        await Tolinku.shutdown()
        URLProtocol.unregisterClass(MockURLProtocol.self)
        MockURLProtocol.reset()
        UserDefaults.standard.removeObject(forKey: Hello.lastSentAppVersionKey)
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func respond(status: Int, body: String) {
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, body.data(using: .utf8)!)
        }
    }

    private func failRequests(with code: URLError.Code) {
        MockURLProtocol.requestHandler = { _ in throw URLError(code) }
    }

    private let readyJSON = """
    {"ok":true,"appspace":{"id":"as_1","name":"Pantry"},"key_type":"publishable","warnings":[]}
    """

    private func send(debug: Bool, appVersion: String? = "1.0 (1)") async {
        let box: LineBox = lines
        await Hello.send(client: client, debug: debug, appVersion: appVersion, log: { box.append($0) })
    }

    private var storedVersion: String? {
        UserDefaults.standard.string(forKey: Hello.lastSentAppVersionKey)
    }

    // MARK: - The request

    func testPostsTheSdkAndVersionWithTheKey() async throws {
        respond(status: 200, body: readyJSON)

        await send(debug: true)

        XCTAssertEqual(MockURLProtocol.requestLog.count, 1)
        let request = try XCTUnwrap(MockURLProtocol.requestLog.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/api/sdk/hello")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "tolk_pub_test")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "TolinkuiOSSDK/\(Tolinku.sdkVersion)")
        let body = try XCTUnwrap(sentJSON(request))
        XCTAssertEqual(body["sdk"] as? String, "ios")
        XCTAssertEqual(body["version"] as? String, Tolinku.sdkVersion)
    }

    // MARK: - When it is sent

    func testReleaseSendsOncePerAppVersion() async {
        respond(status: 200, body: readyJSON)

        await send(debug: false, appVersion: "1.0 (1)")
        await send(debug: false, appVersion: "1.0 (1)")
        XCTAssertEqual(MockURLProtocol.requestLog.count, 1, "the same version must not be sent twice")
        XCTAssertEqual(storedVersion, "1.0 (1)")

        await send(debug: false, appVersion: "1.1 (2)")
        XCTAssertEqual(MockURLProtocol.requestLog.count, 2, "an app update sends it again")
        XCTAssertEqual(storedVersion, "1.1 (2)")
    }

    func testReleaseWithNoAppVersionStillSendsOncePerInstall() async {
        respond(status: 200, body: readyJSON)

        await send(debug: false, appVersion: nil)
        await send(debug: false, appVersion: nil)

        XCTAssertEqual(MockURLProtocol.requestLog.count, 1)
    }

    func testReleaseStoresTheVersionOnlyAfterA2xx() async {
        respond(status: 401, body: #"{"ok":false,"error":"This key was revoked."}"#)

        await send(debug: false)
        XCTAssertNil(storedVersion)

        await send(debug: false)
        XCTAssertEqual(MockURLProtocol.requestLog.count, 2, "an unanswered check-in is tried again next launch")
    }

    func testReleaseLogsNothing() async {
        respond(status: 200, body: readyJSON)
        await send(debug: false)

        UserDefaults.standard.removeObject(forKey: Hello.lastSentAppVersionKey)
        respond(status: 401, body: #"{"ok":false,"error":"This key was revoked."}"#)
        await send(debug: false)

        failRequests(with: .cannotFindHost)
        await send(debug: false)

        XCTAssertEqual(lines.lines, [])
    }

    func testDebugSendsOnEveryConfigure() async {
        respond(status: 200, body: readyJSON)

        await send(debug: true)
        await send(debug: true)
        await send(debug: true)

        XCTAssertEqual(MockURLProtocol.requestLog.count, 3)
        XCTAssertEqual(lines.lines.count, 3)
    }

    // MARK: - Failures

    func testANetworkFailureNeitherThrowsNorRetries() async {
        failRequests(with: .notConnectedToInternet)

        // `send` is not `throws`, so reaching the next line is the assertion.
        await send(debug: true)

        XCTAssertEqual(MockURLProtocol.requestLog.count, 1, "one attempt, no retry")
        XCTAssertNil(storedVersion)
        XCTAssertEqual(lines.lines, ["Tolinku: couldn't reach api.example.com. Check the baseURL in configure."])
    }

    func testAServerErrorIsNotRetried() async {
        respond(status: 500, body: #"{"error":"boom"}"#)

        await send(debug: true)

        XCTAssertEqual(MockURLProtocol.requestLog.count, 1)
        XCTAssertEqual(lines.lines, [], "only 401 and 503 carry a message worth showing")
    }

    func testABadKeyLogsTheServersReason() async {
        respond(status: 401, body: #"{"ok":false,"error":"This is a secret key. Use the publishable key in apps."}"#)

        await send(debug: true)

        XCTAssertEqual(lines.lines, ["Tolinku: This is a secret key. Use the publishable key in apps."])
    }

    func testAServerThatCannotCheckLogsItsReason() async {
        respond(status: 503, body: #"{"ok":false,"error":"Tolinku couldn't check the key just now."}"#)

        await send(debug: true)

        XCTAssertEqual(lines.lines, ["Tolinku: Tolinku couldn't check the key just now."])
    }

    // MARK: - The status line

    func testReadyLine() {
        let data = Data(readyJSON.utf8)
        XCTAssertEqual(
            Hello.statusLine(statusCode: 200, data: data),
            #"Tolinku ready: Appspace "Pantry" (publishable key)"#
        )
    }

    func testReadyLineAppendsWarnings() {
        let data = Data("""
        {"ok":true,"appspace":{"id":"as_1","name":"Pantry"},"key_type":"secret",
         "warnings":["Secret keys don't belong in apps.","No iOS app is set up."]}
        """.utf8)
        XCTAssertEqual(
            Hello.statusLine(statusCode: 200, data: data),
            #"Tolinku ready: Appspace "Pantry" (secret key) Warning: Secret keys don't belong in apps. No iOS app is set up."#
        )
    }

    func testReadyLineWithoutAKeyTypeLeavesTheBracketOut() {
        let data = Data(#"{"ok":true,"appspace":{"name":"Pantry"}}"#.utf8)
        XCTAssertEqual(Hello.statusLine(statusCode: 200, data: data), #"Tolinku ready: Appspace "Pantry""#)
    }

    func testUnreadableAnswersGiveNoLine() {
        XCTAssertNil(Hello.statusLine(statusCode: 200, data: Data("<html>".utf8)))
        XCTAssertNil(Hello.statusLine(statusCode: 401, data: Data()))
        XCTAssertNil(Hello.statusLine(statusCode: 401, data: Data(#"{"ok":false,"error":"  "}"#.utf8)))
        XCTAssertNil(Hello.statusLine(statusCode: 404, data: Data(#"{"error":"Not found"}"#.utf8)))
    }

    func testUnreachableLineNamesTheHost() {
        XCTAssertEqual(
            Hello.unreachableLine(baseURL: "http://192.168.1.20:3000"),
            "Tolinku: couldn't reach 192.168.1.20. Check the baseURL in configure."
        )
    }

    // MARK: - The opt-out, through configure

    /// Hello requests that reached the mock for a given host.
    private func helloRequests(to host: String) -> [URLRequest] {
        MockURLProtocol.requestLog.filter { $0.url?.host == host && $0.url?.path == Hello.path }
    }

    func testConfigureWithSendHelloFalseSendsNothing() async throws {
        // configure uses URLSession.shared, which consults globally registered
        // protocol classes. Removed again in tearDown.
        // A configured SDK left by an earlier test would make configure return early.
        await Tolinku.shutdown()
        URLProtocol.registerClass(MockURLProtocol.self)
        respond(status: 200, body: readyJSON)

        try Tolinku.configure(apiKey: "tolk_pub_test", baseURL: "https://hello-off.example.com", sendHello: false)
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertTrue(helloRequests(to: "hello-off.example.com").isEmpty)
    }

    func testConfigureSendsHelloByDefault() async throws {
        await Tolinku.shutdown()
        URLProtocol.registerClass(MockURLProtocol.self)
        respond(status: 200, body: readyJSON)

        try Tolinku.configure(apiKey: "tolk_pub_test", baseURL: "https://hello-on.example.com")

        // Fire and forget, so wait for it rather than for configure.
        for _ in 0..<50 where helloRequests(to: "hello-on.example.com").isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(helloRequests(to: "hello-on.example.com").count, 1)
    }
}

/// Collects logged lines from whichever thread logs them.
private final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        stored.append(line)
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
