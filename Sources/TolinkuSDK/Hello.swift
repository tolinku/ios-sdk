import Foundation
import os.log

/// The one check-in the SDK makes after ``Tolinku/configure(apiKey:baseURL:sendHello:)``.
///
/// It tells the server this SDK started, and tells the developer whether the
/// key works: in debug builds the answer is logged as one line, so a wrong key
/// or base URL shows up on the first launch rather than as deep links that
/// quietly never match.
///
/// One attempt with a short time limit, no retries, nothing thrown. In release
/// builds it is sent once per app version (so once per install and once per
/// update); in debug builds on every configure, so the line appears each launch.
enum Hello {

    /// Where the app version of the last answered check-in is kept.
    ///
    /// Internal rather than private so a test can clear it between cases.
    static let lastSentAppVersionKey = "tolinku_hello_app_version"

    static let path = "/v1/api/sdk/hello"

    /// Seconds before giving up. Nothing waits on this request, but a hung one
    /// should not linger for URLSession's default minute.
    static let timeout: TimeInterval = 10

    /// True in a debug build of the app. A Swift package is compiled from
    /// source in the app's own configuration, so this follows the app.
    static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Whether the body is Tolinku's own success answer, `{"ok": true, ...}`.
    static func isAccepted(_ data: Data) -> Bool {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return object?["ok"] as? Bool == true
    }

    /// The app's version and build, e.g. "2.4.0 (118)", or nil if the bundle
    /// declares neither. The build number is included so a TestFlight build of
    /// the same marketing version still counts as an update.
    static var currentAppVersion: String? {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        switch (short, build) {
        case let (short?, build?): return "\(short) (\(build))"
        case let (short?, nil): return short
        case let (nil, build?): return build
        case (nil, nil): return nil
        }
    }

    /// Send the check-in if it is due, and in debug builds log what came back.
    ///
    /// Never throws. Every failure, including no network, ends silently in a
    /// release build and as one log line in a debug build.
    ///
    /// - Parameters:
    ///   - client: The configured client; the request uses its base URL, key
    ///     and User-Agent.
    ///   - debug: Whether this is a debug build. Sends every time and logs when
    ///     true; sends once per app version and logs nothing when false.
    ///   - appVersion: The app's version, compared with the last one answered.
    ///   - log: Where the status line goes. The system log unless a test says
    ///     otherwise.
    static func send(
        client: Client,
        debug: Bool,
        appVersion: String?,
        log: @Sendable (String) -> Void = { line in
            os_log(.default, log: .default, "%{public}@", line)
        }
    ) async {
        // An app without a version still gets one check-in per install: ""
        // is stored after the first answer and matches every launch after it.
        let version = appVersion ?? ""
        if !debug, UserDefaults.standard.string(forKey: lastSentAppVersionKey) == version {
            return
        }

        let line: String?
        do {
            let (data, response) = try await client.postOnce(
                path: path,
                body: HelloRequest(sdk: "ios", version: Tolinku.sdkVersion),
                authenticated: true,
                timeout: timeout
            )
            // Stored only once the server has answered yes. A 401 or 503 is
            // worth asking about again on the next launch, and so is a 200 that
            // isn't Tolinku's answer (a captive portal or proxy page).
            if (200...299).contains(response.statusCode), isAccepted(data) {
                UserDefaults.standard.set(version, forKey: lastSentAppVersionKey)
            }
            line = statusLine(statusCode: response.statusCode, data: data)
        } catch {
            // A cancelled request is the app going away, not a bad base URL.
            if error is CancellationError { return }
            if case TolinkuError.networkError(let urlError) = error, urlError.code == .cancelled { return }
            line = unreachableLine(baseURL: client.baseURL)
        }

        if debug, let line {
            log(line)
        }
    }

    /// The line for an answer from the server, or nil when there is nothing
    /// worth saying (a status other than 2xx, 401 or 503, or a body that
    /// cannot be read).
    static func statusLine(statusCode: Int, data: Data) -> String? {
        let body = try? JSONDecoder().decode(HelloResponse.self, from: data)

        if (200...299).contains(statusCode) {
            guard let name = body?.appspace?.name else { return nil }
            var line = "Tolinku ready: Appspace \"\(name)\""
            if let keyType = body?.keyType, !keyType.isEmpty {
                line += " (\(keyType) key)"
            }
            let warnings = (body?.warnings ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !warnings.isEmpty {
                line += " Warning: " + warnings.joined(separator: " ")
            }
            return line
        }

        if statusCode == 401 || statusCode == 503,
           let error = body?.error?.trimmingCharacters(in: .whitespacesAndNewlines),
           !error.isEmpty {
            return "Tolinku: \(error)"
        }

        return nil
    }

    /// The line for a request that never got an answer.
    static func unreachableLine(baseURL: String) -> String {
        let host = URL(string: baseURL)?.host ?? baseURL
        return "Tolinku: couldn't reach \(host). Check the baseURL in configure."
    }
}

/// Body of the check-in.
struct HelloRequest: Encodable, Sendable {
    let sdk: String
    let version: String
}

/// What the check-in answers. Every field is optional so a reply missing one
/// still yields what it does carry.
struct HelloResponse: Decodable, Sendable {
    struct Appspace: Decodable, Sendable {
        let id: String?
        let name: String?
    }

    let ok: Bool?
    let appspace: Appspace?
    let keyType: String?
    let warnings: [String]?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case appspace
        case keyType = "key_type"
        case warnings
        case error
    }
}
