import Foundation
#if canImport(UIKit)
import UIKit
import UniformTypeIdentifiers
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif

/// Tolinku Stamp: exact deferred deep linking on iPhone.
///
/// iOS has no install referrer, so ``DeferredDeepLink/claimDeferredLink(appspaceId:force:)``
/// matches an install to its link by device signals, which is a best guess.
/// Stamp is the exact path. When someone taps a store button on a Tolinku
/// page, the tap also copies a link with a one-time code on it. After the
/// install, the app shows Apple's Paste button; one tap on it hands the SDK the
/// code, and the install is matched to the link exactly.
///
/// Both taps are the person's own. A web page may only copy during a real tap,
/// and an app may only read the clipboard without an "Allow Paste?" alert
/// through the Paste button. Nothing here reads the clipboard on its own.
///
/// Typical first launch:
///
/// ```swift
/// let deferred = try Tolinku.requireShared().deferred
/// if await deferred.stamp.isLikelyAvailable() {
///     // Show TolinkuStampButton (UIKit) or TolinkuStampPasteButton (SwiftUI)
///     // in onboarding. Its result is the link; nil means fall back:
///     // try await deferred.claimDeferredLink()
/// } else {
///     let link = try await deferred.claimDeferredLink()
/// }
/// ```
///
/// Needs iOS 16 for the Paste button. On iOS 15, ``isLikelyAvailable()``
/// returns false and the signal claim runs as before.
public final class Stamp: Sendable {

    /// The query parameter the copied link carries the code in. Matches the server.
    public static let parameterName = "tolk_s"

    private let client: Client

    init(client: Client) {
        self.client = client
    }

    // MARK: - Reading a pasted value

    /// The Stamp code in a pasted value, or nil if it holds none.
    ///
    /// The value is whatever the person pasted, which may be anything they had
    /// copied, so only a link carrying a well-formed `tolk_s` parameter counts.
    public static func code(in pasted: String) -> String? {
        let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 2048,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let value = components.queryItems?.first(where: { $0.name == parameterName })?.value
        else { return nil }
        return isWellFormed(value) ? value : nil
    }

    /// 16 to 43 characters of base64url, as the server issues them.
    static func isWellFormed(_ code: String) -> Bool {
        guard (16...43).contains(code.count) else { return false }
        return code.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9", "-", "_": return true
            default: return false
            }
        }
    }

    // MARK: - Whether to show the Paste button

    /// Whether the clipboard probably holds a Stamp link, checked without
    /// reading it, so no "Allow Paste?" alert is shown.
    ///
    /// False once a deferred claim has been made on this device, on iOS 15 and
    /// earlier (no Paste button there), and when the clipboard holds nothing
    /// that looks like a web link. True means "worth showing the Paste button",
    /// not "certainly ours": the content can only be read once the person taps.
    public func isLikelyAvailable() async -> Bool {
        if DeferredDeepLink.alreadyAttempted() { return false }
        #if os(iOS) || os(visionOS)
        if #available(iOS 16, *) {
            return await Self.clipboardLooksLikeALink()
        }
        return false
        #else
        return false
        #endif
    }

    #if os(iOS) || os(visionOS)
    @available(iOS 16, *)
    @MainActor
    private static func clipboardLooksLikeALink() async -> Bool {
        let board = UIPasteboard.general
        // hasStrings and hasURLs are documented as not notifying the person.
        guard board.hasStrings || board.hasURLs else { return false }
        return await withCheckedContinuation { continuation in
            board.detectPatterns(for: [UIPasteboard.DetectionPattern.probableWebURL]) { result in
                switch result {
                case .success(let found):
                    continuation.resume(returning: found.contains(.probableWebURL))
                case .failure:
                    continuation.resume(returning: false)
                }
            }
        }
    }
    #endif

    // MARK: - Claiming

    /// Claim the deferred link a pasted value names.
    ///
    /// Records the claim attempt when the server gives a real answer, so a later
    /// ``DeferredDeepLink/claimDeferredLink(appspaceId:force:)`` does not ask
    /// again after a match. A miss (no code in the paste, or a code already used
    /// or expired) is not recorded, so the signal claim can still run.
    ///
    /// - Parameters:
    ///   - pasted: What the person pasted.
    ///   - appspaceId: Optional, as for the other deferred claims: the API key
    ///     already says which Appspace this is. Nil or blank means left out.
    ///   - clearClipboard: Remove our link from the clipboard once it is used, if
    ///     nothing else was copied meanwhile. Done without reading the clipboard.
    /// - Returns: The link, or nil when there was nothing to claim.
    @discardableResult
    public func claim(
        pasted: String,
        appspaceId: String? = nil,
        clearClipboard: Bool = true
    ) async throws -> DeferredDeepLinkResponse? {
        guard let code = Self.code(in: pasted) else { return nil }
        #if os(iOS) || os(visionOS)
        // Never read the clipboard's content here: outside the Paste tap that
        // shows the "Allow Paste?" alert. Its change count is safe to read, and
        // unchanged means it still holds the link just pasted.
        var countBefore: Int?
        if clearClipboard {
            countBefore = await MainActor.run { UIPasteboard.general.changeCount }
        }
        #endif
        let link = try await claim(code: code, appspaceId: appspaceId)
        #if os(iOS) || os(visionOS)
        if let countBefore {
            // The code is spent either way (used now, or already used or expired),
            // so the link goes. Writing to the clipboard never shows an alert.
            await MainActor.run {
                if UIPasteboard.general.changeCount == countBefore { UIPasteboard.general.items = [] }
            }
        }
        #endif
        return link
    }

    /// Claim a deferred link by a Stamp code already taken out of a paste.
    @discardableResult
    public func claim(code: String, appspaceId: String? = nil) async throws -> DeferredDeepLinkResponse? {
        guard Self.isWellFormed(code) else { return nil }
        let trimmedId = appspaceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = ClaimByStampRequest(
            code: code,
            appspaceId: (trimmedId?.isEmpty ?? true) ? nil : trimmedId,
            platform: "ios"
        )
        do {
            let response: DeferredDeepLinkResponse = try await client.post(
                path: "/v1/api/deferred/claim-by-stamp",
                body: body,
                authenticated: true
            )
            DeferredDeepLink.rememberAttempt()
            return response
        } catch TolinkuError.httpError(let statusCode, _, _) where statusCode == 404 {
            return nil
        }
    }
}

/// Request body for claiming a deferred link by a Stamp code.
public struct ClaimByStampRequest: Codable, Sendable {
    public let code: String
    /// Left out of the request when nil: the server takes the Appspace from the API key.
    public let appspaceId: String?
    public let platform: String

    enum CodingKeys: String, CodingKey {
        case code
        case appspaceId = "appspace_id"
        case platform
    }
}

#if os(iOS) || os(visionOS)

/// Apple's Paste button, wired to Tolinku Stamp, for UIKit.
///
/// Put it in onboarding with your own words around it, such as "Continue where
/// you left off". Apple draws the button and sets its label; you can change its
/// look by passing a `configuration` to the initializer, but not its word.
/// Tapping it never shows the "Allow Paste?" alert.
///
/// ```swift
/// let button = TolinkuStampButton { result in
///     switch result {
///     case .success(let link?): route(to: link.deepLinkPath)
///     case .success(nil):       fallBackToSignals()
///     case .failure(let error): log(error)
///     }
/// }
/// ```
@available(iOS 16, *)
@MainActor
public final class TolinkuStampButton: UIView {

    public typealias Completion = @MainActor (Result<DeferredDeepLinkResponse?, Error>) -> Void

    private let appspaceId: String?
    private let completion: Completion
    private let pasteControl: UIPasteControl

    public init(
        appspaceId: String? = nil,
        configuration: UIPasteControl.Configuration? = nil,
        completion: @escaping Completion
    ) {
        self.appspaceId = appspaceId
        self.completion = completion
        // Read once, here: UIPasteControl doesn't pick up later changes to it.
        self.pasteControl = UIPasteControl(configuration: configuration ?? Self.defaultConfiguration())
        super.init(frame: .zero)
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [
            UTType.plainText.identifier,
            UTType.url.identifier,
        ])
        pasteControl.target = self
        pasteControl.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pasteControl)
        NSLayoutConstraint.activate([
            pasteControl.leadingAnchor.constraint(equalTo: leadingAnchor),
            pasteControl.trailingAnchor.constraint(equalTo: trailingAnchor),
            pasteControl.topAnchor.constraint(equalTo: topAnchor),
            pasteControl.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        accessibilityIdentifier = "tolinku-stamp-button"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Icon and label, rounded, the system's colours.
    public static func defaultConfiguration() -> UIPasteControl.Configuration {
        let c = UIPasteControl.Configuration()
        c.displayMode = .iconAndLabel
        c.cornerStyle = .capsule
        return c
    }

    public override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        itemProviders.contains {
            $0.canLoadObject(ofClass: NSString.self) || $0.canLoadObject(ofClass: NSURL.self)
        }
    }

    public override func paste(itemProviders: [NSItemProvider]) {
        let appspaceId = self.appspaceId
        let completion = self.completion
        Task { @MainActor in
            let pasted = await Self.firstString(in: itemProviders)
            guard let pasted, let tolinku = Tolinku.shared else {
                completion(pasted == nil ? .success(nil) : .failure(TolinkuError.notConfigured))
                return
            }
            do {
                let link = try await tolinku.deferred.stamp.claim(pasted: pasted, appspaceId: appspaceId)
                completion(.success(link))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// The pasted text, or a pasted link as text.
    private static func firstString(in providers: [NSItemProvider]) async -> String? {
        for provider in providers {
            if provider.canLoadObject(ofClass: NSString.self),
               let text = await loadString(from: provider) {
                return text
            }
            if provider.canLoadObject(ofClass: NSURL.self),
               let url = await loadURL(from: provider) {
                return url.absoluteString
            }
        }
        return nil
    }

    // String and URL, not NSString and NSURL: values that are Sendable can cross
    // from the provider's completion queue under strict concurrency.
    private static func loadString(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: String.self) { value, _ in
                continuation.resume(returning: value)
            }
        }
    }

    private static func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { value, _ in
                continuation.resume(returning: value)
            }
        }
    }
}

#if canImport(SwiftUI)
/// Apple's Paste button, wired to Tolinku Stamp, for SwiftUI.
///
/// ```swift
/// TolinkuStampPasteButton { result in … }
/// ```
///
/// Same rules as ``TolinkuStampButton``: Apple draws it and sets its label, and
/// tapping it never shows the "Allow Paste?" alert.
@available(iOS 16, *)
public struct TolinkuStampPasteButton: View {

    private let appspaceId: String?
    private let completion: @MainActor (Result<DeferredDeepLinkResponse?, Error>) -> Void

    public init(
        appspaceId: String? = nil,
        completion: @escaping @MainActor (Result<DeferredDeepLinkResponse?, Error>) -> Void
    ) {
        self.appspaceId = appspaceId
        self.completion = completion
    }

    public var body: some View {
        PasteButton(payloadType: String.self) { strings in
            let appspaceId = self.appspaceId
            let completion = self.completion
            Task { @MainActor in
                guard let pasted = strings.first else {
                    completion(.success(nil))
                    return
                }
                guard let tolinku = Tolinku.shared else {
                    completion(.failure(TolinkuError.notConfigured))
                    return
                }
                do {
                    let link = try await tolinku.deferred.stamp.claim(pasted: pasted, appspaceId: appspaceId)
                    completion(.success(link))
                } catch {
                    completion(.failure(error))
                }
            }
        }
        .accessibilityIdentifier("tolinku-stamp-button")
    }
}
#endif

#endif
