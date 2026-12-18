import ApelinProtocol
import Foundation
import KWWKAI

/// Balance queries for providers with a documented endpoint, plus the relay
/// protocols Apelin can auto-detect on an OpenAI-compatible base URL.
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
        return signed(url, credentials.access)
    }

    private static func signed(_ url: URL, _ key: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return request
    }

    // MARK: - Relay protocols on a configured base URL

    struct Candidate: Sendable, Equatable {
        var source: String
        var url: URL
    }

    /// Candidate balance endpoints derived from the endpoint the user configured.
    /// Never invents a host: every URL shares the base URL's scheme, host and port.
    static func candidates(base: String, key: String) -> [Candidate] {
        guard !key.isEmpty, key.utf8.count <= 4096, key.utf8.allSatisfy({ (33 ... 126).contains($0) }),
              let parts = URLComponents(string: base), let host = parts.host?.lowercased(), !host.isEmpty,
              ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil else { return [] }
        let scheme = parts.scheme?.lowercased() ?? "https"
        let port = parts.port.map { ":\($0)" } ?? ""
        let origin = "\(scheme)://\(host)\(port)"
        let prefix = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // `/v1/`-style deployments keep their prefix; bare hosts get the documented roots.
        let prefixPath = prefix.isEmpty ? "" : prefix + "/"
        var list: [Candidate] = []
        var seen = Set<URL>()
        func add(_ source: String, _ path: String) {
            guard let url = URL(string: origin + "/" + path), seen.insert(url).inserted else { return }
            list.append(Candidate(source: source, url: url))
        }
        for (source, path) in [
            ("deepseek", "user/balance"),
            ("openrouter", "api/v1/credits"),
            ("one-api", "api/user/self"),
            ("one-api", "api/usage/token"),
            ("new-api", "api/user/self"),
        ] {
            add(source, prefixPath + path)
        }
        if !prefix.isEmpty {
            // DeepSeek- and OpenRouter-style paths sit at the host root, not under /v1.
            add("deepseek", "user/balance")
            add("openrouter", "api/v1/credits")
        }
        return list
    }

    static func query(provider: AgentProvider, base: String, key: String, protocolHint: String?, fetch: Fetch = fetch) async -> AgentBalanceResponse {
        let ordered = candidates(base: base, key: key)
        guard !ordered.isEmpty else {
            return AgentBalanceResponse(provider: provider, status: .unsupported, message: "This endpoint has no usable balance address.")
        }
        let hint = protocolHint ?? "auto"
        let orderedByHint = ordered.filter { $0.source == hint } + ordered.filter { $0.source != hint }
        var last: AgentBalanceResponse?
        for candidate in orderedByHint {
            try? Task.checkCancellation()
            do {
                let (data, response) = try await fetch(signed(candidate.url, key))
                guard response.url == candidate.url else { continue }
                switch response.statusCode {
                case 200:
                    if let parsed = parseRelay(data, source: candidate.source) {
                        var result = parsed
                        result.provider = provider
                        result.checkedAt = Date()
                        result.source = candidate.source
                        return result
                    }
                    last = AgentBalanceResponse(provider: provider, status: .invalidResponse)
                case 401, 403:
                    last = AgentBalanceResponse(provider: provider, status: .permissionDenied, message: "The endpoint rejected this key for balance queries. It may still work for chat.")
                case 429:
                    last = AgentBalanceResponse(provider: provider, status: .rateLimited)
                case 404, 405:
                    continue
                default:
                    last = AgentBalanceResponse(provider: provider, status: .unavailable)
                }
            } catch is CancellationError {
                return AgentBalanceResponse(provider: provider, status: .unavailable)
            } catch let error as URLError where error.code == .timedOut {
                last = AgentBalanceResponse(provider: provider, status: .timedOut)
            } catch {
                last = AgentBalanceResponse(provider: provider, status: .unavailable)
            }
        }
        var response = last ?? AgentBalanceResponse(provider: provider, status: .unavailable)
        response.message = response.message ?? "This endpoint does not report a balance."
        return response
    }

    /// Parses every documented relay shape. A shape that does not match is skipped.
    static func parseRelay(_ data: Data, source: String) -> AgentBalanceResponse? {
        guard data.count <= maximumBytes, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let body = (object["data"] as? [String: Any]) ?? object
        switch source {
        case "deepseek":
            let parsed = parse(data, provider: .deepSeek)
            return parsed.status == .available ? parsed : nil
        case "openrouter":
            let parsed = parse(data, provider: .openRouter)
            return parsed.status == .available ? parsed : nil
        case "new-api", "one-api":
            guard let quota = number(body["quota"] ?? body["remain_quota"] ?? body["total_available"]) else { return nil }
            let used = number(body["used_quota"] ?? body["used"]) ?? 0
            let granted = number(body["total_granted"])
            let unitPerUSD = number(body["quota_per_unit"]) ?? 500_000
            guard unitPerUSD > 0 else { return nil }
            let remaining = quota / unitPerUSD
            let amount = AgentBalanceAmount(
                currency: "USD",
                remaining: String(format: "%.2f", remaining),
                granted: granted.map { String(format: "%.2f", $0 / unitPerUSD) },
                toppedUp: nil,
                totalCredits: nil,
                totalUsage: String(format: "%.2f", used / unitPerUSD),
            )
            return AgentBalanceResponse(provider: .openAICompatible, status: .available, balances: [amount], isAvailable: remaining > 0)
        default:
            return nil
        }
    }

    /// Booleans, nulls and non-finite values are rejected instead of becoming zero.
    private static func number(_ value: Any?) -> Double? {
        if value is Bool { return nil }
        if let value = value as? Double { return value.isFinite ? value : nil }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue.isFinite ? value.doubleValue : nil }
        if let value = value as? String { let parsed = Double(value); return (parsed?.isFinite ?? false) ? parsed : nil }
        return nil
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
                return AgentBalanceResponse(provider: provider, status: .available, balances: amounts, isAvailable: body.is_available, checkedAt: Date(), source: "deepseek")
            case .openRouter:
                let body = try decoder.decode(OpenRouterBalance.self, from: data).data
                guard body.total_credits.value >= 0, body.total_usage.value >= 0 else { throw InvalidResponse() }
                var credits = body.total_credits.value, usage = body.total_usage.value, remaining = Decimal()
                guard NSDecimalSubtract(&remaining, &credits, &usage, .plain) == .noError, !remaining.isNaN else { throw InvalidResponse() }
                let amount = AgentBalanceAmount(currency: "USD", remaining: NSDecimalNumber(decimal: remaining).stringValue, totalCredits: body.total_credits.text, totalUsage: body.total_usage.text)
                return AgentBalanceResponse(provider: provider, status: .available, balances: [amount], checkedAt: Date(), source: "openrouter")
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