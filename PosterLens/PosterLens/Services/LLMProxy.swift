import Foundation
#if canImport(FirebaseCore) && canImport(FirebaseAppCheck)
import FirebaseCore
import FirebaseAppCheck
#endif

enum LLMProvider: String {
    case openai
    case perplexity
}

/// Every OpenAI and Perplexity call goes through the PosterLens gateway
/// (`/v2/llm/<provider>/chat`). The app holds no provider keys: the server adds
/// them from Secret Manager, so keys can be rotated without an App Store update.
/// The request and response bodies are the providers' own chat-completions format.
enum LLMProxy {

    /// Set once by configureAppCheck(). Checked instead of FirebaseApp.app(),
    /// which logs a warning whenever it is called before configure().
    private static var firebaseConfigured = false

    static func url(for provider: LLMProvider) -> URL {
        URL(string: "\(Config.gatewayBaseURL)/v2/llm/\(provider.rawValue)/chat")!
    }

    /// True when the gateway key is present in Secrets.plist.
    static var isConfigured: Bool {
        !Config.gatewayAPIKey.isEmpty
    }

    /// A POST request to the proxy with the gateway headers set. Add the JSON body,
    /// then send it with `dataTask(with:)` or call `attachAppCheckToken(to:)` first.
    static func request(for provider: LLMProvider) -> URLRequest {
        var request = URLRequest(url: url(for: provider))
        request.httpMethod = "POST"
        // The gateway allows 100 s; reasoning models can be slow.
        request.timeoutInterval = 90
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue(Config.gatewayAPIKey, forHTTPHeaderField: "x-api-key")
        return request
    }

    /// Adds a short-lived App Check token proving the request comes from the real app.
    /// Does nothing until the Firebase App Check package is added to the project.
    static func attachAppCheckToken(to request: inout URLRequest) async {
        #if canImport(FirebaseCore) && canImport(FirebaseAppCheck)
        guard firebaseConfigured else { return }
        do {
            let token = try await AppCheck.appCheck().token(forcingRefresh: false)
            request.setValue(token.token, forHTTPHeaderField: "X-Firebase-AppCheck")
        } catch {
            print("⚠️ App Check token unavailable: \(error.localizedDescription)")
        }
        #endif
    }

    /// Drop-in replacement for `URLSession.shared.dataTask(with:completionHandler:)`
    /// that attaches the App Check token before sending.
    static func dataTask(
        with request: URLRequest,
        completionHandler: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void
    ) -> LLMProxyTask {
        LLMProxyTask(request: request, completionHandler: completionHandler)
    }

    /// Call once at launch, before any request.
    static func configureAppCheck() {
        #if canImport(FirebaseCore) && canImport(FirebaseAppCheck)
        guard Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist") != nil else {
            print("⚠️ GoogleService-Info.plist missing: App Check disabled")
            return
        }
        guard !firebaseConfigured else { return }
        AppCheck.setAppCheckProviderFactory(PosterLensAppCheckProviderFactory())
        FirebaseApp.configure()
        firebaseConfigured = true
        #endif
    }
}

final class LLMProxyTask {
    private let request: URLRequest
    private let completionHandler: @Sendable (Data?, URLResponse?, Error?) -> Void

    fileprivate init(request: URLRequest, completionHandler: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) {
        self.request = request
        self.completionHandler = completionHandler
    }

    func resume() {
        let request = self.request
        let completionHandler = self.completionHandler
        Task {
            var authorized = request
            await LLMProxy.attachAppCheckToken(to: &authorized)
            URLSession.shared.dataTask(with: authorized, completionHandler: completionHandler).resume()
        }
    }
}

#if canImport(FirebaseCore) && canImport(FirebaseAppCheck)
/// App Attest on devices; the debug provider in the simulator (register the debug
/// token it prints in the Firebase console under App Check → Manage debug tokens).
final class PosterLensAppCheckProviderFactory: NSObject, AppCheckProviderFactory {
    func createProvider(with app: FirebaseApp) -> AppCheckProvider? {
        #if targetEnvironment(simulator)
        return AppCheckDebugProvider(app: app)
        #else
        return AppAttestProvider(app: app)
        #endif
    }
}
#endif
