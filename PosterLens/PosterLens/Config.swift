import Foundation

/// Central configuration for PosterLens app
struct Config {

    // MARK: - RAG Evidence API

    /// PosterLens API Gateway. Serves /v2/evidence and the LLM proxy (/v2/llm/...).
    static let gatewayBaseURL = "https://posterlens-gateway-173xx7rs.nw.gateway.dev"

    /// Evidence API endpoint (API Gateway URL)
    static let evidenceAPIURL = "\(gatewayBaseURL)/v2/evidence"

    /// Evidence API key (loaded from Secrets.plist)
    static let evidenceAPIKey: String = {
        SecretManager.shared.loadAPIKey(for: "Evidence_API_Key")
    }()

    /// Key the gateway checks on every route. It is not a provider key: it only
    /// identifies the app to the gateway (restrict it to the iOS bundle ID in Google Cloud).
    static var gatewayAPIKey: String { evidenceAPIKey }
}
