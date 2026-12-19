import Foundation

/// Queries a saved account, never an arbitrary URL or a key supplied by the app.
public struct AgentBalanceRequest: OperationRequest {
    public typealias Response = AgentBalanceResponse
    public static let operation = AppOperation.agentBalance
    public var provider: AgentProvider
    /// Forces a refresh past the cached snapshot, when the app asks for one explicitly.
    public var refresh: Bool?
    public init(provider: AgentProvider, refresh: Bool? = nil) {
        self.provider = provider; self.refresh = refresh
    }
}

public enum AgentBalanceStatus: String, Codable, Sendable {
    case available, unsupported, notSignedIn, permissionDenied, rateLimited, timedOut, unavailable, invalidResponse
}

/// Decimal strings preserve money precision. Currencies are not combined or converted.
public struct AgentBalanceAmount: Codable, Sendable, Equatable {
    public var currency: String
    public var remaining: String
    public var granted: String?
    public var toppedUp: String?
    public var totalCredits: String?
    public var totalUsage: String?

    public init(currency: String, remaining: String, granted: String? = nil, toppedUp: String? = nil, totalCredits: String? = nil, totalUsage: String? = nil) {
        self.currency = currency; self.remaining = remaining; self.granted = granted
        self.toppedUp = toppedUp; self.totalCredits = totalCredits; self.totalUsage = totalUsage
    }
}

public struct AgentBalanceResponse: Codable, Sendable, Equatable {
    public var provider: AgentProvider
    public var status: AgentBalanceStatus
    public var balances: [AgentBalanceAmount]
    /// DeepSeek's account availability, independent of whether the query succeeded.
    public var isAvailable: Bool?
    public var checkedAt: Date?
    /// Locally generated explanation only; upstream error bodies are never returned.
    public var message: String?
    /// Which balance API answered, e.g. `new-api`, `one-api`, `openrouter`, `deepseek`.
    public var source: String?

    public init(provider: AgentProvider, status: AgentBalanceStatus, balances: [AgentBalanceAmount] = [], isAvailable: Bool? = nil, checkedAt: Date? = nil, message: String? = nil, source: String? = nil) {
        self.provider = provider; self.status = status; self.balances = balances
        self.isAvailable = isAvailable; self.checkedAt = checkedAt; self.message = message; self.source = source
    }
}

public extension ApelinService {
    func agentBalance(provider: AgentProvider, refresh: Bool? = nil) async throws -> AgentBalanceResponse {
        try await send(AgentBalanceRequest(provider: provider, refresh: refresh))
    }
}
