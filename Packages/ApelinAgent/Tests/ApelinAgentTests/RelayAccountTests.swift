@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

@Suite("Relay accounts, custom endpoint balances and connection probes")
struct RelayAccountTests {
    private static let base = "https://relay.example.com/v1"

    @Test
    func `relay keys merge by id and never drop a stored key`() throws {
        let existing = [AccountDesk.StoredRelayAccount(id: "a", name: "one", enabled: true, apiKey: "key-a")]
        let merged = AccountDesk.mergedRelayAccounts(
            [AgentRelayAccount(id: "a", name: "one", enabled: true), AgentRelayAccount(id: "b", name: "two", enabled: true, apiKey: "key-b")],
            existing: existing,
        )
        let rows = try #require(merged)
        #expect(rows.map(\.id) == ["a", "b"])
        #expect(rows.map(\.apiKey) == ["key-a", "key-b"])
        // A row whose key is unknown cannot be stored.
        #expect(AccountDesk.mergedRelayAccounts([AgentRelayAccount(id: "c", name: "three", enabled: true)], existing: existing) == nil)
        // At least one enabled key must remain.
        #expect(AccountDesk.mergedRelayAccounts(
            [AgentRelayAccount(id: "a", name: "one", enabled: false)], existing: existing,
        ) == nil)
    }

    @Test
    func `relay rows are validated with the rest of the form`() throws {
        let good = try AccountDesk.validated(
            [
                .displayName: "星驰", .baseURL: Self.base, .apiKey: "sk-1", .color: "blue",
                .apiFormat: "chat-completions", .balanceEnabled: "1", .balanceProtocol: "auto",
                .refreshMinutes: "15", .warnThreshold: "1.00",
                .relayAccounts: #"[{"id":"a","name":"one","enabled":true,"apiKey":"sk-2"}]"#,
            ],
            for: .openAICompatible, requiresDefaultModel: false,
        )
        #expect(good[.relayAccounts] != nil)
        #expect(throws: ApelinError.self) {
            try AccountDesk.validated([.relayAccounts: #"[{"id":"a","name":"","enabled":true,"apiKey":"sk-2"}]"#], for: .openAICompatible)
        }
        #expect(throws: ApelinError.self) {
            try AccountDesk.validated([.refreshMinutes: "7"], for: .openAICompatible)
        }
        #expect(throws: ApelinError.self) {
            try AccountDesk.validated([.balanceProtocol: "unknown"], for: .openAICompatible)
        }
        // Other providers cannot carry relay keys.
        #expect(throws: ApelinError.self) {
            try AccountDesk.validated([.relayAccounts: "[]"], for: .deepSeek)
        }
    }

    @Test
    func `a hidden name row never blocks saving a custom endpoint`() throws {
        // The editor can send a form without the presentation rows it does not show.
        let accepted = try AccountDesk.validated(
            [.baseURL: Self.base, .apiKey: "sk-1", .defaultModel: "gpt-6-astra"],
            for: .openAICompatible, requiresDefaultModel: false,
        )
        #expect(accepted[.displayName] == "relay.example.com")
        #expect(accepted[.apiFormat] == "chat-completions" && accepted[.color] == "blue")
        // A name that is typed is kept as typed.
        let named = try AccountDesk.validated(
            [.displayName: "星驰", .baseURL: Self.base, .apiKey: "sk-1"],
            for: .openAICompatible, requiresDefaultModel: false,
        )
        #expect(named[.displayName] == "星驰")
        // An unreadable name is cleaned rather than refused, and a blank one falls back to the host.
        let odd = try AccountDesk.validated(
            [.displayName: "  星驰\n\tx  ", .baseURL: Self.base, .apiKey: "sk-1"],
            for: .openAICompatible, requiresDefaultModel: false,
        )
        #expect(odd[.displayName] == "星驰  x")
        let long = try AccountDesk.validated(
            [.displayName: String(repeating: "n", count: 80), .baseURL: Self.base, .apiKey: "sk-1"],
            for: .openAICompatible, requiresDefaultModel: false,
        )
        #expect(long[.displayName]?.count == 64)
        // The key, the address and the model stay mandatory.
        for missing: [AgentSignInField: String] in [
            [.baseURL: Self.base, .defaultModel: "m"],
            [.apiKey: "sk-1", .defaultModel: "m"],
            [.apiKey: "sk-1", .baseURL: Self.base],
        ] {
            #expect(throws: ApelinError.self) { try AccountDesk.validated(missing, for: .openAICompatible) }
        }
    }

    @Test
    func `balance candidates stay on the configured host`() {
        let candidates = ProviderBalance.candidates(base: Self.base, key: "sk-1")
        #expect(!candidates.isEmpty)
        for candidate in candidates {
            #expect(candidate.url.host == "relay.example.com")
            #expect(candidate.url.path.hasPrefix("/v1/") || candidate.url.path.hasPrefix("/"))
        }
        #expect(ProviderBalance.candidates(base: "https://", key: "sk-1").isEmpty)
        #expect(ProviderBalance.candidates(base: Self.base, key: "").isEmpty)
    }

    @Test
    func `new-api and one-api shapes parse into money`() throws {
        let body = Data(#"{"data":{"quota":2500000,"used_quota":500000,"quota_per_unit":500000}}"#.utf8)
        for source in ["new-api", "one-api"] {
            let parsed = try #require(ProviderBalance.parseRelay(body, source: source))
            #expect(parsed.status == .available)
            #expect(parsed.balances.first?.remaining == "5.00")
            #expect(parsed.balances.first?.totalUsage == "1.00")
        }
        #expect(ProviderBalance.parseRelay(body, source: "openrouter") == nil)
    }

    @Test
    func `candidate probe reports the answering protocol`() async throws {
        let key = OAuthCredentials(
            access: "relay-key", refresh: "", expires: .max,
            extras: [
                AgentSignInField.baseURL.rawValue: .string(Self.base),
                AgentSignInField.apiFormat.rawValue: .string("chat-completions"),
                AgentSignInField.relayAccounts.rawValue: .string(#"[{"id":"a","name":"one","enabled":true,"apiKey":"relay-key-2"}]"#),
            ],
        )
        let desk = AccountDesk(store: DeliveredCredentialSource([AgentProvider.openAICompatible.storeID: key]))
        let result = await desk.balance(for: .openAICompatible) { request in
            let body = request.url?.path.contains("user/balance") == true
                ? Data(#"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"8.5","granted_balance":"0","topped_up_balance":"8.5"}]}"#.utf8)
                : Data("{}".utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(result.status == .available)
        #expect(result.source == "deepseek")
        #expect(result.balances.first?.currency == "CNY")
    }
}