import Foundation
import AuthenticationServices
import CryptoKit

// MARK: - OAuth Configuration

enum OAuthProvider: String, Codable, CaseIterable {
    case openAI
    case google

    var displayName: String {
        switch self {
        case .openAI: return "OpenAI (ChatGPT)"
        case .google: return "Google (Gemini)"
        }
    }

    // OpenAI OAuth client ID. Set BISCUITS_OPENAI_CLIENT_ID environment variable
    // or replace this placeholder with your registered client ID from
    // https://platform.openai.com/settings/organization/apps
    private static let defaultOpenAIClientID = ProcessInfo.processInfo.environment["BISCUITS_OPENAI_CLIENT_ID"] ?? "YOUR_OPENAI_CLIENT_ID_HERE"

    var clientID: String {
        switch self {
        case .openAI:
            return Self.defaultOpenAIClientID
        case .google: return "" // User must provide their own Google Cloud OAuth Client ID
        }
    }

    var authorizationURL: URL {
        switch self {
        case .openAI: return URL(string: "https://auth.openai.com/oauth/authorize")!
        case .google: return URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        }
    }

    var tokenURL: URL {
        switch self {
        case .openAI: return URL(string: "https://auth.openai.com/oauth/token")!
        case .google: return URL(string: "https://oauth2.googleapis.com/token")!
        }
    }

    var scopes: String {
        switch self {
        case .openAI: return "openid profile email"
        case .google: return "https://www.googleapis.com/auth/generative-language"
        }
    }

    var redirectScheme: String { "biscuits-app" }
    var redirectURI: String { "\(redirectScheme)://oauth/callback" }
}

// MARK: - OAuth Token

struct OAuthToken: Codable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var tokenType: String
    var idToken: String?
    var provider: OAuthProvider

    var isExpired: Bool {
        guard let exp = expiresAt else { return false }
        return Date() >= exp.addingTimeInterval(-300) // Refresh 5 min early
    }

    var bearerValue: String { "\(tokenType) \(accessToken)" }
}

// MARK: - OAuth Error

enum OAuthError: LocalizedError {
    case missingClientID, invalidState, tokenExchangeFailed(String), refreshFailed(String)
    case userCancelled, networkError(String), noRefreshToken

    var errorDescription: String? {
        switch self {
        case .missingClientID: return "OAuth Client ID not configured."
        case .invalidState: return "OAuth state mismatch — possible CSRF attack."
        case .tokenExchangeFailed(let m): return "Token exchange failed: \(m)"
        case .refreshFailed(let m): return "Token refresh failed: \(m)"
        case .userCancelled: return "Login cancelled."
        case .networkError(let m): return "Network error: \(m)"
        case .noRefreshToken: return "No refresh token available. Please log in again."
        }
    }
}

// MARK: - PKCE Helper

private struct PKCEChallenge {
    let verifier: String
    let challenge: String

    init() {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        // If SecRandomCopyBytes fails, `bytes` is all-zeros — the PKCE
        // verifier would be predictable. Crash rather than proceed.
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        self.verifier = Data(bytes).base64URLEncoded
        let hash = SHA256.hash(data: Data(verifier.utf8))
        self.challenge = Data(hash).base64URLEncoded
    }
}

private extension Data {
    var base64URLEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - OAuth Manager

@MainActor
final class OAuthManager: ObservableObject {
    @Published var isAuthenticating = false
    @Published var error: OAuthError?
    @Published private(set) var tokens: [OAuthProvider: OAuthToken] = [:]

    private let session: URLSession
    /// Workspace-scoped credential vault. Replaces the Keychain-backed
    /// storage that earlier versions used — OAuth bearer tokens now live
    /// in `<workspace>/Credentials/oauth_tokens.enc`.
    private let credentials: CredentialStore
    private var pendingPKCE: PKCEChallenge?
    private var pendingState: String?
    private var pendingProvider: OAuthProvider?

    /// Settings store reference for reading user-configured OAuth client IDs
    /// (e.g., `openAIClientID`). When set, the settings value takes priority
    /// over the environment variable and compiled-in default.
    weak var settingsStore: BiscuitsSettingsStore?

    init(session: URLSession = .shared, credentials: CredentialStore = .shared) {
        self.session = session
        self.credentials = credentials
        loadTokens()
    }

    // MARK: - Public API

    /// Resolve the effective client ID for a provider. Checks (in order):
    /// 1. User-configured value in BiscuitsSettings (encrypted at rest)
    /// 2. Environment variable override
    /// 3. Compiled-in default (OpenAI only)
    private func resolveClientID(for provider: OAuthProvider, googleClientID: String? = nil) throws -> String {
        switch provider {
        case .openAI:
            // Settings take highest priority — user explicitly configured it.
            if let settingsID = settingsStore?.settings.openAIClientID.nilIfBiscuitsEmpty {
                return settingsID
            }
            return provider.clientID  // falls through to env var, then compiled default
        case .google:
            if let settingsID = settingsStore?.settings.googleClientID.nilIfBiscuitsEmpty {
                return settingsID
            }
            guard let gID = googleClientID, !gID.isEmpty else { throw OAuthError.missingClientID }
            return gID
        }
    }

    /// Start the OAuth login flow — returns the authorization URL to open in a browser.
    func startLogin(provider: OAuthProvider, googleClientID: String? = nil) throws -> URL {
        let clientID = try resolveClientID(for: provider, googleClientID: googleClientID)

        let pkce = PKCEChallenge()
        let state = UUID().uuidString

        self.pendingPKCE = pkce
        self.pendingState = state
        self.pendingProvider = provider
        self.isAuthenticating = true
        self.error = nil

        guard var components = URLComponents(url: provider.authorizationURL, resolvingAgainstBaseURL: false) else {
            throw OAuthError.tokenExchangeFailed("Invalid authorization URL for \(provider.displayName)")
        }
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: provider.redirectURI),
            URLQueryItem(name: "scope", value: provider.scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]

        if provider == .google {
            components.queryItems?.append(URLQueryItem(name: "access_type", value: "offline"))
            components.queryItems?.append(URLQueryItem(name: "prompt", value: "consent"))
        }

        guard let authURL = components.url else {
            throw OAuthError.tokenExchangeFailed("Could not build authorization URL for \(provider.displayName)")
        }
        return authURL
    }

    /// Handle the OAuth callback URL after the user authorizes.
    func handleCallback(url: URL, googleClientID: String? = nil) async throws {
        guard let provider = pendingProvider,
              let pkce = pendingPKCE,
              let expectedState = pendingState else {
            throw OAuthError.invalidState
        }

        // Defense-in-depth: confirm the incoming URL actually matches the
        // provider's registered redirect. Without this, any URL (from an
        // unrelated app-registered scheme handler, a rogue MCP plugin that
        // can call `open(url:)`, etc.) whose `state` we happen to recognise
        // would be accepted. PKCE still protects the code→token exchange,
        // but state-confusion between providers or replay across runs is
        // cheap to close here.
        let expectedScheme = provider.redirectScheme.lowercased()
        guard url.scheme?.lowercased() == expectedScheme,
              (url.host ?? "").lowercased() == "oauth",
              url.path == "/callback" || url.path == "" || url.path == "/" else {
            throw OAuthError.invalidState
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw OAuthError.tokenExchangeFailed("Malformed callback URL")
        }
        // Check for OAuth error response before looking for code/state.
        if let error = components.queryItems?.first(where: { $0.name == "error" })?.value {
            let desc = components.queryItems?.first(where: { $0.name == "error_description" })?.value ?? ""
            throw OAuthError.tokenExchangeFailed("Provider returned error: \(error) \(desc)")
        }
        guard let code = components.queryItems?.first(where: { $0.name == "code" })?.value,
              let state = components.queryItems?.first(where: { $0.name == "state" })?.value else {
            throw OAuthError.tokenExchangeFailed("Missing code or state in callback")
        }

        // Constant-time compare to prevent timing side-channel on the
        // CSRF token. `==` leaks token length and prefix via early exit.
        guard CryptoUtilities.constantTimeEquals(
            Array(state.utf8), Array(expectedState.utf8)
        ) else { throw OAuthError.invalidState }

        let clientID = try resolveClientID(for: provider, googleClientID: googleClientID)

        let token = try await exchangeCodeForToken(
            provider: provider,
            code: code,
            codeVerifier: pkce.verifier,
            clientID: clientID
        )

        tokens[provider] = token
        saveToken(token, for: provider)

        pendingPKCE = nil
        pendingState = nil
        pendingProvider = nil
        isAuthenticating = false
    }

    /// Cancel the current login flow.
    func cancelLogin() {
        pendingPKCE = nil
        pendingState = nil
        pendingProvider = nil
        isAuthenticating = false
    }

    /// Get a valid access token, refreshing if needed.
    func validToken(for provider: OAuthProvider, googleClientID: String? = nil) async throws -> OAuthToken {
        guard var token = tokens[provider] else {
            throw OAuthError.tokenExchangeFailed("Not logged in to \(provider.displayName)")
        }

        if token.isExpired {
            token = try await refreshToken(token, googleClientID: googleClientID)
            tokens[provider] = token
            saveToken(token, for: provider)
        }

        return token
    }

    /// Check if a provider has a stored token.
    func isLoggedIn(provider: OAuthProvider) -> Bool {
        tokens[provider] != nil
    }

    /// Log out from a provider.
    func logout(provider: OAuthProvider) {
        tokens.removeValue(forKey: provider)
        credentials.delete(key: "oauth_token_\(provider.rawValue)")
    }

    // MARK: - Token Exchange

    private func exchangeCodeForToken(provider: OAuthProvider, code: String, codeVerifier: String, clientID: String) async throws -> OAuthToken {
        let body: [String: String] = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": provider.redirectURI,
            "client_id": clientID,
            "code_verifier": codeVerifier,
        ]

        let data = try await postTokenRequest(url: provider.tokenURL, body: body)
        return try parseTokenResponse(data, provider: provider)
    }

    // MARK: - Token Refresh

    private func refreshToken(_ token: OAuthToken, googleClientID: String? = nil) async throws -> OAuthToken {
        guard let refreshToken = token.refreshToken else { throw OAuthError.noRefreshToken }

        let clientID: String
        do {
            clientID = try resolveClientID(for: token.provider, googleClientID: googleClientID)
        } catch {
            // During refresh, a missing client ID means we can't proceed.
            throw OAuthError.refreshFailed("Cannot resolve client ID for \(token.provider.displayName)")
        }

        let body: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
        ]

        let data = try await postTokenRequest(url: token.provider.tokenURL, body: body)
        var newToken = try parseTokenResponse(data, provider: token.provider)
        // Keep the refresh token if the server didn't return a new one
        if newToken.refreshToken == nil { newToken.refreshToken = refreshToken }
        return newToken
    }

    // MARK: - HTTP

    private func postTokenRequest(url: URL, body: [String: String]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        // `application/x-www-form-urlencoded` is NOT the same as a URL query
        // string: inside form-urlencoded, `+` decodes to a literal space, and
        // `&`/`=` are field separators. `.urlQueryAllowed` preserves all three
        // unencoded, so a refresh token, auth code, or client ID containing
        // any of them would be silently mangled by the token endpoint (values
        // with `+` become corrupted, values with `&` or `=` inject bogus
        // fields). Use a strict allowlist of unreserved characters per
        // RFC 3986 §2.3 so every non-alphanumeric byte is percent-encoded.
        let bodyString = body.map { "\(Self.formEncode($0.key))=\(Self.formEncode($0.value))" }
            .joined(separator: "&")
        request.httpBody = bodyString.data(using: .utf8)
        request.timeoutInterval = 30

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let errorBody = String(data: data, encoding: .utf8) ?? ""
            throw OAuthError.tokenExchangeFailed("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0): \(String(errorBody.prefix(300)))")
        }
        return data
    }

    /// Percent-encode a string for `application/x-www-form-urlencoded` using
    /// the RFC 3986 unreserved set (A-Z a-z 0-9 `-` `_` `.` `~`). Every other
    /// byte, including `+`, `=`, `&`, `/`, `?`, `#`, `%`, and whitespace, is
    /// encoded as `%XX` so the server's form parser receives exactly the
    /// bytes we intended.
    private static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func parseTokenResponse(_ data: Data, provider: OAuthProvider) throws -> OAuthToken {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String else {
            throw OAuthError.tokenExchangeFailed("Invalid token response")
        }

        let expiresIn = json["expires_in"] as? TimeInterval
        return OAuthToken(
            accessToken: accessToken,
            refreshToken: json["refresh_token"] as? String,
            expiresAt: expiresIn.map { Date().addingTimeInterval($0) },
            tokenType: json["token_type"] as? String ?? "Bearer",
            idToken: json["id_token"] as? String,
            provider: provider
        )
    }

    // MARK: - Persistence (workspace Credentials vault)

    private func saveToken(_ token: OAuthToken, for provider: OAuthProvider) {
        guard let data = try? JSONEncoder().encode(token) else { return }
        credentials.save(key: "oauth_token_\(provider.rawValue)", data: data)
    }

    private func loadTokens() {
        for provider in OAuthProvider.allCases {
            if let data = credentials.load(key: "oauth_token_\(provider.rawValue)"),
               let token = try? JSONDecoder().decode(OAuthToken.self, from: data) {
                tokens[provider] = token
            }
        }
    }
}
