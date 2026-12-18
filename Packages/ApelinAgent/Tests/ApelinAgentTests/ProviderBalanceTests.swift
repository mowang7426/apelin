@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

@Suite("Official provider balances: parsing and endpoint gates")
struct ProviderBalanceTests {
    static let deepSeek = Data(#"{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"0.30","granted_balance":"0.10","topped_up_balance":"0.20"},{"currency":"USD","total_balance":"-1.25","granted_balance":"0","topped_up_balance":"-1.25"}]}"#.utf8)
    static let openRouter = Data(#"{"data":{"total_credits":0.3,"total_usage":0.1}}"#.utf8)
    private static let apiKey = OAuthCredentials(
        access: "test-balance-key", refresh: "", expires: .max,
        extras: [ProviderModels.signInMethodExtra: .string(AgentSignInMethod.apiKey.rawValue)],
    )
    private static let noFetch: ProviderBalance.Fetch = { _ in
        Issue.record("An unsupported or unsigned account made a network request")
        throw CancellationError()
    }

    @Test
    func `preserves multiple currencies account availability and exact decimals`() {
        let result = ProviderBalance.parse(Self.deepSeek, provider: .deepSeek)
        #expect(result.status == .available)
        #expect(result.isAvailable == false)
        #expect(result.checkedAt != nil)
        #expect(result.balances == [
            AgentBalanceAmount(currency: "CNY", remaining: "0.3", granted: "0.1", toppedUp: "0.2"),
            AgentBalanceAmount(currency: "USD", remaining: "-1.25", granted: "0", toppedUp: "-1.25"),
        ])
        let router = ProviderBalance.parse(Self.openRouter, provider: .openRouter)
        #expect(router.status == .available)
        #expect(router.balances == [AgentBalanceAmount(currency: "USD", remaining: "0.2", totalCredits: "0.3", totalUsage: "0.1")])
        let overdrawn = ProviderBalance.parse(Data(#"{"data":{"total_credits":1,"total_usage":2}}"#.utf8), provider: .openRouter)
        #expect(overdrawn.balances.first?.remaining == "-1")
    }

    @Test(arguments: [
        #"{}"#,
        #"{"data":{"total_credits":true,"total_usage":0}}"#,
        #"{"data":{"total_credits":null,"total_usage":0}}"#,
        #"{"data":{"total_credits":"NaN","total_usage":0}}"#,
        #"{"data":{"total_credits":"Infinity","total_usage":0}}"#,
        #"{"data":{"total_credits":"1usd","total_usage":0}}"#,
        #"{"data":{"total_credits":"1\n","total_usage":0}}"#,
        #"{"data":{"total_credits":-1,"total_usage":0}}"#,
        #"{"data":{"total_credits":1,"total_usage":-1}}"#,
        #"{"data":{"total_credits":"123456789012345678901234567890123456789","total_usage":0}}"#,
    ])
    func `malformed money is not a zero balance`(_ json: String) {
        let result = ProviderBalance.parse(Data(json.utf8), provider: .openRouter)
        #expect(result.status == .invalidResponse)
        #expect(result.balances.isEmpty)
    }

    @Test(arguments: [
        #"{"is_available":true,"balance_infos":[]}"#,
        #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"1"}]}"#,
        #"{"is_available":true,"balance_infos":[{"currency":"SECRET","total_balance":"1","granted_balance":"0","topped_up_balance":"1"}]}"#,
        #"{"is_available":"true","balance_infos":[]}"#,
    ])
    func `rejects incomplete deepseek responses`(_ json: String) {
        #expect(ProviderBalance.parse(Data(json.utf8), provider: .deepSeek).status == .invalidResponse)
    }

    @Test
    func `bounded parser and wire round trip`() throws {
        #expect(ProviderBalance.parse(Data(repeating: 32, count: ProviderBalance.maximumBytes + 1), provider: .openRouter).status == .invalidResponse)
        let original = ProviderBalance.parse(Self.deepSeek, provider: .deepSeek)
        let decoded = try JSONDecoder().decode(AgentBalanceResponse.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
        #expect(AgentBalanceRequest.operation == .agentBalance)
        #expect(AppOperation.agentBalance.domain == .agent)
        let request = try JSONDecoder().decode(AgentBalanceRequest.self, from: Data(#"{"provider":"deepSeek"}"#.utf8))
        #expect(request.provider == .deepSeek)
    }

    @Test
    func `only official provider identities can select an endpoint`() async {
        let store = DeliveredCredentialSource()
        let desk = AccountDesk(store: store)
        for provider in AgentProvider.signInOrder where provider != .deepSeek && provider != .openRouter
            && provider.kind != .openAICompatible {
            #expect(ProviderBalance.endpoint(provider) == nil)
            #expect(ProviderBalance.parse(Self.openRouter, provider: provider).status == .unsupported)
            let result = await desk.balance(for: provider, fetch: Self.noFetch)
            #expect(result.status == .unsupported)
        }
        #expect(ProviderBalance.endpoint(.openAICompatibleEndpoint(7)) == nil)
        // Custom endpoints are queried through their own configured base URL.
        for provider: AgentProvider in [.openAICompatible, .openAICompatibleEndpoint(7)] {
            let result = await desk.balance(for: provider, fetch: Self.noFetch)
            #expect(result.status == .notSignedIn)
        }
        for provider: AgentProvider in [.deepSeek, .openRouter] {
            let result = await desk.balance(for: provider, fetch: Self.noFetch)
            #expect(result.status == .notSignedIn)
        }
    }

    @Test
    func `fixed HTTPS GET accepts API keys but never custom hosts or OAuth`() async throws {
        let key = Self.apiKey
        let deep = try #require(ProviderBalance.request(.deepSeek, credentials: key))
        #expect(deep.url?.absoluteString == "https://api.deepseek.com/user/balance")
        #expect(deep.httpMethod == "GET" && deep.httpBody == nil && deep.timeoutInterval == 10)
        let router = try #require(ProviderBalance.request(.openRouter, credentials: key))
        #expect(router.url?.absoluteString == "https://openrouter.ai/api/v1/credits")
        for url in ["https://evil.invalid", "http://api.deepseek.com", "https://api.deepseek.com.evil.invalid", "https://user@api.deepseek.com", "https://api.deepseek.com:444", "https://api.deepseek.com?key=x"] {
            var modified = key
            modified.extras[AgentSignInField.baseURL.rawValue] = .string(url)
            #expect(ProviderBalance.request(.deepSeek, credentials: modified) == nil)
            let result = await ProviderBalance.query(.deepSeek, credentials: modified, fetch: Self.noFetch)
            #expect(result.status == .unsupported)
        }
        for modified in [
            OAuthCredentials(access: "test", refresh: "refresh", expires: .max),
            OAuthCredentials(access: "test", refresh: "", expires: 123),
            OAuthCredentials(access: "test\r\ninjected", refresh: "", expires: .max),
            OAuthCredentials(access: "", refresh: "", expires: .max),
            OAuthCredentials(access: "test", refresh: "", expires: .max, extras: [ProviderModels.signInMethodExtra: .string("browser")]),
            OAuthCredentials(access: "test", refresh: "", expires: .max, extras: [ProviderModels.signInMethodExtra: .bool(true)]),
        ] {
            #expect(ProviderBalance.request(.openRouter, credentials: modified) == nil)
        }
    }

    @Test
    func `stored account fetch and errors never return secrets or upstream bodies`() async throws {
        var key = Self.apiKey
        key.access = "test-balance-key-SECRET"
        let desk = AccountDesk(store: DeliveredCredentialSource([AgentProvider.openRouter.storeID: key]))
        let result = await desk.balance(for: .openRouter) { request in
            (Self.openRouter, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(result.status == .available)
        for (code, status): (Int, AgentBalanceStatus) in [(401, .permissionDenied), (403, .permissionDenied), (429, .rateLimited), (500, .unavailable), (302, .unavailable)] {
            let response = await desk.balance(for: .openRouter) { request in
                (Data("upstream-SECRET".utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
            }
            #expect(response.status == status)
            let wire = String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
            #expect(!wire.contains("SECRET") && response.balances.isEmpty)
        }
        let timeout = await desk.balance(for: .openRouter) { _ in throw URLError(.timedOut) }
        #expect(timeout.status == .timedOut)
        let mismatch = await desk.balance(for: .openRouter) { _ in
            (Self.openRouter, HTTPURLResponse(url: URL(string: "https://evil.invalid")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(mismatch.status == .unavailable)
    }
}
