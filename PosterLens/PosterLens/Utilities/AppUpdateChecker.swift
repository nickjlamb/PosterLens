import Foundation

/// Asks the server (`/v2/app-config`) whether this build should prompt the user to update.
/// The versions are set on the server (MIN_APP_VERSION / LATEST_APP_VERSION), so you can
/// switch a prompt on or off without shipping anything.
@MainActor
final class AppUpdateChecker: ObservableObject {

    enum Prompt: Equatable {
        case none
        /// Dismissible "update available".
        case available(message: String)
        /// Blocking screen: this build is no longer supported.
        case required(message: String)
    }

    struct RemoteConfig: Decodable {
        let minimumVersion: String
        let latestVersion: String
        let message: String
    }

    static let appStoreURL = URL(string: "https://apps.apple.com/app/id6745453368")!

    @Published private(set) var prompt: Prompt = .none

    private let dismissedKey = "AppUpdateChecker.dismissedLatestVersion"
    private var latestVersion = ""
    private var lastCheck: Date?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// Call at launch and when the app comes to the foreground. Silent on any failure:
    /// being offline must never show an update prompt.
    func check() async {
        if let lastCheck, Date().timeIntervalSince(lastCheck) < 600 { return }
        lastCheck = Date()

        var request = URLRequest(url: URL(string: "\(Config.gatewayBaseURL)/v2/app-config")!)
        request.timeoutInterval = 10
        request.addValue(Config.gatewayAPIKey, forHTTPHeaderField: "x-api-key")

        guard let result = try? await URLSession.shared.data(for: request) else { return }
        let (data, response) = result
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let config = try? JSONDecoder().decode(RemoteConfig.self, from: data) else { return }

        latestVersion = config.latestVersion
        prompt = Self.decide(
            current: currentVersion,
            config: config,
            dismissedLatest: UserDefaults.standard.string(forKey: dismissedKey)
        )
    }

    /// "Not now" on the dismissible prompt: don't ask again until a newer version is announced.
    func dismissAvailable() {
        guard case .available = prompt else { return }
        UserDefaults.standard.set(latestVersion, forKey: dismissedKey)
        prompt = .none
    }

    /// "Update" on the dismissible prompt: hide it for now; it comes back on a later
    /// check if the user didn't actually update.
    func hideAvailable() {
        guard case .available = prompt else { return }
        prompt = .none
    }

    nonisolated static func decide(current: String, config: RemoteConfig, dismissedLatest: String?) -> Prompt {
        if isVersion(current, lowerThan: config.minimumVersion) {
            let text = config.message.isEmpty
                ? "This version of PosterLens is no longer supported. Please update to keep scanning and summarising posters."
                : config.message
            return .required(message: text)
        }
        if !config.latestVersion.isEmpty,
           isVersion(current, lowerThan: config.latestVersion),
           dismissedLatest != config.latestVersion {
            let text = config.message.isEmpty
                ? "PosterLens \(config.latestVersion) is available on the App Store."
                : config.message
            return .available(message: text)
        }
        return .none
    }

    /// Numeric comparison: "2.10" > "2.9", "2.2" == "2.2.0". Non-numeric parts count as 0.
    nonisolated static func isVersion(_ a: String, lowerThan b: String) -> Bool {
        let lhs = a.split(separator: ".").map { Int($0) ?? 0 }
        let rhs = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(lhs.count, rhs.count) {
            let l = i < lhs.count ? lhs[i] : 0
            let r = i < rhs.count ? rhs[i] : 0
            if l != r { return l < r }
        }
        return false
    }
}
