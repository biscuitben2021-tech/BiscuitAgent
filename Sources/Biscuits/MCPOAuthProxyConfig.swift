import Foundation

/// Configuration for the Cloudflare Workers OAuth proxy.
/// The proxy handles OAuth 2.1 token exchange so the app never sees provider client_secrets.
/// Deploy using the template: github.com/cloudflare/ai/tree/main/demos/remote-mcp-github-oauth
enum MCPOAuthProxy {
    /// Base URL of the deployed Cloudflare Worker.
    static let baseURL = "https://proxy.biscuits.app"

    /// Build the authorization URL for a given provider.
    /// The proxy will redirect to the provider's OAuth page and handle the token exchange.
    static func authURL(for provider: String, codeChallenge: String, state: String) -> URL {
        var components = URLComponents(string: "\(baseURL)/auth/\(provider)")
            ?? URLComponents(string: baseURL)!
        components.queryItems = [
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "redirect_uri", value: "biscuits-app://mcp-oauth/callback"),
        ]
        return components.url ?? URL(string: baseURL)!
    }

    /// Exchange the one-time code from the proxy callback for tokens.
    static func exchangeURL(code: String) -> URL {
        var components = URLComponents(string: "\(baseURL)/exchange")
            ?? URLComponents(string: baseURL)!
        components.queryItems = [URLQueryItem(name: "code", value: code)]
        return components.url ?? URL(string: baseURL)!
    }

    /// Refresh an expired token.
    static func refreshURL(provider: String) -> URL {
        URL(string: "\(baseURL)/refresh/\(provider)") ?? URL(string: baseURL)!
    }
}
