import ApelinProtocol
import Foundation
import KWWKAI

/// Only documented account-balance APIs. No model calls, OAuth refresh, or usage estimates.
enum ProviderBalance {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    static let maximumBytes = 64 * 1024

    static func endpoint(_ provider: AgentProvider) -> URL? {
        switch provider {
        case .deepSeek: URL(string: "https://api.deepseek.com/user/balance")
        case .openRouter: URL(string: "https://openrouter.ai/api/v1/credits")
        default: nil
        }
    }

    /// Reject OAuth credentials and custom endpoints even when imported under an official ID.
    static func request(_ provider: AgentProvider, credentials: OAuthCredentials) -> URLRequest? {
        guard let url = endpoint(provider), credentials.refresh.isEmpty, credentials.expires == .max,
              ProviderModels.usesAPIKey(provider, credentials: credentials),
              !credentials.access.isEmpty, credentials.access.utf8.count <= 4096,
              credentials.access.utf8.allSatisfy({ (33 ... 126).contains($0) }) else { return nil }
        if let method = credentials.extras[ProviderModels.signInMethodExtra] {
            guard case let .string(value) = method, value == AgentSignInMethod.apiKey.rawValue else { return nil }
        }
        if let base = credentials.extras[AgentSignInField.baseURL.rawValue] {
            guard case let .string(value) = base, let parts = URLComponents(string: value),
                  parts.scheme?.lowercased() == "https", parts.host?.lowercased() == url.host,
                  parts.port == nil || parts.port == 443, parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil else { return nil }
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func query(_ provider: AgentProvider, credentials: OAuthCredentials, fetch: Fetch = fetch) async -> AgentBalanceResponse {
        guard let request = request(provider, credentials: credentials) else {
            return AgentBalanceResponse(provider: provider, status: .unsupported, message: "Balance queries require a saved API key for an official DeepSeek or OpenRouter account.")
        }
        do {
            try Task.checkCancellation()
            let (data, response) = try await fetch(request)
            guard response.url == request.url else { return AgentBalanceResponse(provider: provider, status: .unavailable) }
            switch response.statusCode {
            case 200: return parse(data, provider: provider)
            case 401, 403:
                return AgentBalanceResponse(provider: provider, status: .permissionDenied, message: "The provider denied balance access. Check the API key and account permissions; OpenRouter organization keys may require additional permissions.")
            case 429: return AgentBalanceResponse(provider: provider, status: .rateLimited)
            default: return AgentBalanceResponse(provider: provider, status: .unavailable)
            }
        } catch let error as URLError where error.code == .timedOut {
            return AgentBalanceResponse(provider: provider, status: .timedOut)
        } catch {
            // Never surface a transport error, credential, request, or upstream body.
            return AgentBalanceResponse(provider: provider, status: .unavailable)
        }
    }

    static func parse(_ data: Data, provider: AgentProvider) -> AgentBalanceResponse {
        guard endpoint(provider) != nil else { return AgentBalanceResponse(provider: provider, status: .unsupported) }
        guard data.count <= maximumBytes else { return AgentBalanceResponse(provider: provider, status: .invalidResponse) }
        do {
            let decoder = JSONDecoder()
            switch provider {
            case .deepSeek:
                let body = try decoder.decode(DeepSeekBalance.self, from: data)
                guard !body.balance_infos.isEmpty, body.balance_infos.count <= 16 else { throw InvalidResponse() }
                var currencies = Set<String>()
                let amounts = try body.balance_infos.map { item -> AgentBalanceAmount in
                    guard item.currency.utf8.count == 3, item.currency.utf8.allSatisfy({ (65 ... 90).contains($0) }),
                          currencies.insert(item.currency).inserted else { throw InvalidResponse() }
                    return AgentBalanceAmount(currency: item.currency, remaining: item.total_balance.text, granted: item.granted_balance.text, toppedUp: item.topped_up_balance.text)
                }
                return AgentBalanceResponse(provider: provider, status: .available, balances: amounts, isAvailable: body.is_available, checkedAt: Date())
            case .openRouter:
                let body = try decoder.decode(OpenRouterBalance.self, from: data).data
                guard body.total_credits.value >= 0, body.total_usage.value >= 0 else { throw InvalidResponse() }
                var credits = body.total_credits.value, usage = body.total_usage.value, remaining = Decimal()
                guard NSDecimalSubtract(&remaining, &credits, &usage, .plain) == .noError, !remaining.isNaN else { throw InvalidResponse() }
                let amount = AgentBalanceAmount(currency: "USD", remaining: NSDecimalNumber(decimal: remaining).stringValue, totalCredits: body.total_credits.text, totalUsage: body.total_usage.text)
                return AgentBalanceResponse(provider: provider, status: .available, balances: [amount], checkedAt: Date())
            default: return AgentBalanceResponse(provider: provider, status: .unsupported)
            }
        } catch {
            return AgentBalanceResponse(provider: provider, status: .invalidResponse)
        }
    }

    private struct InvalidResponse: Error {}

    /// Reject booleans, null, partial numbers, NaN, infinity, and excessive precision.
    private struct Money: Decodable {
        let value: Decimal
        var text: String { NSDecimalNumber(decimal: value).stringValue }
        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                guard text.count <= 64,
                      text.range(of: #"^[+-]?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil,
                      text.prefix(while: { $0 != "e" && $0 != "E" }).filter(\.isNumber).count <= 38,
                      let parsed = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), !parsed.isNaN else { throw InvalidResponse() }
                value = parsed
            } else {
                value = try container.decode(Decimal.self)
                guard !value.isNaN else { throw InvalidResponse() }
            }
        }
    }

    private struct DeepSeekBalance: Decodable {
        let is_available: Bool
        let balance_infos: [Balance]
        struct Balance: Decodable {
            let currency: String
            let total_balance: Money
            let granted_balance: Money
            let topped_up_balance: Money
        }
    }

    private struct OpenRouterBalance: Decodable {
        let data: Balance
        struct Balance: Decodable {
            let total_credits: Money
            let total_usage: Money
        }
    }

    /// Ephemeral, bounded, no redirects (including same-host redirects), cookies, or persistence.
    static func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw InvalidResponse() }
        // Do not read or parse error bodies, which may contain sensitive information.
        guard http.statusCode == 200 else { return (Data(), http) }
        guard http.expectedContentLength <= Int64(maximumBytes) else { throw InvalidResponse() }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw InvalidResponse() }
            data.append(byte)
        }
        return (data, http)
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
