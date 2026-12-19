import Foundation

public struct AgentCredentialImportRequest: OperationRequest {
    public typealias Response = AgentCredentialImportResponse
    public static let operation = AppOperation.agentCredentialImport
    public init() {}
}

public struct AgentCredentialImportResponse: Codable, Sendable, Equatable {
    public var stored: [String]
    public var rejected: [String]
    public var available: [String]

    public init(stored: [String] = [], rejected: [String] = [], available: [String] = []) {
        self.stored = stored; self.rejected = rejected; self.available = available
    }
}

public enum AgentSignInMethod: String, Codable, Sendable { case deviceCode, browser, apiKey }

public enum AgentSignInField: String, Codable, Sendable, CaseIterable {
    case apiKey
    case baseURL = "baseUrl"
    case defaultModel, callbackURL
    case displayName, apiFormat, userAgent, headers, group, color
    case balanceEnabled, balanceProtocol, refreshMinutes, warnThreshold
    case relayAccounts
}

public struct AgentAccount: Codable, Sendable, Equatable {
    public var provider: AgentProvider
    public var method: AgentSignInMethod
    public var alternativeMethods: [AgentSignInMethod]?
    public var signedIn: Bool
    public var account: String?
    public var displayName: String?
    public var group: String?
    public var color: String?
    public var apiFormat: String?
    public var expiresAt: Date?
    public var models: [String]?
    public var usesAPIKey: Bool?
    public var reasoningEfforts: [String: [AgentReasoningEffort]]?
    public var serviceTiers: [String: [AgentServiceTier]]?
    /// Balance polling settings saved with the account.
    public var balanceEnabled: Bool?
    public var balanceProtocol: String?
    public var refreshMinutes: Int?
    public var warnThreshold: String?
    /// Additional API keys managed as relay accounts, used in order.
    public var relayAccounts: [AgentRelayAccount]?
    public var isAPIKeyAccount: Bool {
        usesAPIKey ?? (method == .apiKey)
    }

    public init(
        provider: AgentProvider, method: AgentSignInMethod, alternativeMethods: [AgentSignInMethod]? = nil,
        signedIn: Bool, account: String? = nil, displayName: String? = nil, group: String? = nil, color: String? = nil,
        apiFormat: String? = nil, expiresAt: Date? = nil, models: [String]? = nil,
        usesAPIKey: Bool? = nil, reasoningEfforts: [String: [AgentReasoningEffort]]? = nil,
        serviceTiers: [String: [AgentServiceTier]]? = nil,
        balanceEnabled: Bool? = nil, balanceProtocol: String? = nil, refreshMinutes: Int? = nil, warnThreshold: String? = nil,
        relayAccounts: [AgentRelayAccount]? = nil,
    ) {
        self.provider = provider; self.method = method; self.alternativeMethods = alternativeMethods
        self.signedIn = signedIn; self.account = account; self.displayName = displayName; self.group = group
        self.color = color; self.apiFormat = apiFormat; self.expiresAt = expiresAt; self.models = models
        self.usesAPIKey = usesAPIKey; self.reasoningEfforts = reasoningEfforts; self.serviceTiers = serviceTiers
        self.balanceEnabled = balanceEnabled; self.balanceProtocol = balanceProtocol
        self.refreshMinutes = refreshMinutes; self.warnThreshold = warnThreshold; self.relayAccounts = relayAccounts
    }
}

/// One API key inside an OpenAI-compatible endpoint, tried in list order.
public struct AgentRelayAccount: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var enabled: Bool
    /// Present only when the list is created or replaced; stored keys never travel back to the app.
    public var apiKey: String?

    public init(id: String, name: String, enabled: Bool = true, apiKey: String? = nil) {
        self.id = id; self.name = name; self.enabled = enabled; self.apiKey = apiKey
    }
}

public struct AgentAccountListRequest: OperationRequest {
    public typealias Response = AgentAccountListResponse
    public static let operation = AppOperation.agentAccountList
    public init() {}
}

public struct AgentAccountListResponse: Codable, Sendable, Equatable {
    public var accounts: [AgentAccount]
    public init(accounts: [AgentAccount] = []) {
        self.accounts = accounts
    }
}

public struct AgentAPIConfigurationRequest: OperationRequest {
    public typealias Response = AgentAPIConfigurationResponse
    public static let operation = AppOperation.agentAPIConfiguration
    public var provider: AgentProvider
    public init(provider: AgentProvider) {
        self.provider = provider
    }
}

public struct AgentAPIConfigurationResponse: Codable, Sendable {
    public var values: [String: String]
    public init(values: [String: String]) {
        self.values = values
    }
}

public struct AgentModelListRequest: OperationRequest {
    public typealias Response = AgentModelListResponse
    public static let operation = AppOperation.agentModelList
    public static let maximumLimitsAsked = 256
    public var provider: AgentProvider
    /// Unsaved API-key form values used for a one-shot model discovery request.
    /// These values are never persisted by the worker.
    public var candidateValues: [String: String]?
    public var limitsFor: [String]?
    public init(provider: AgentProvider, candidateValues: [String: String]? = nil, limitsFor: [String]? = nil) {
        self.provider = provider; self.candidateValues = candidateValues; self.limitsFor = limitsFor
    }
}

public struct AgentModelListResponse: Codable, Sendable {
    public var models: [String]
    public var limits: [String: AgentModelLimits]?
    public init(models: [String], limits: [String: AgentModelLimits]? = nil) {
        self.models = models; self.limits = limits
    }
}

public struct AgentModelActivateRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.agentModelActivate
    public var provider: AgentProvider
    public var models: [String]
    public init(provider: AgentProvider, models: [String]) {
        self.provider = provider; self.models = models
    }
}

public struct AgentSignInRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.agentSignIn
    public static let timeoutSeconds = 15 * 60
    public var provider: AgentProvider
    public var method: AgentSignInMethod?
    public init(provider: AgentProvider, method: AgentSignInMethod? = nil) {
        self.provider = provider; self.method = method
    }
}

public struct AgentSignInRespondRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentSignInRespond
    public var taskID: TaskID
    public var values: [String: String]
    public var verifyModel: Bool?

    public init(taskID: TaskID, values: [String: String], verifyModel: Bool? = nil) {
        self.taskID = taskID; self.values = values; self.verifyModel = verifyModel
    }

    public init(taskID: TaskID, fields: [AgentSignInField: String], verifyModel: Bool? = nil) {
        self.init(taskID: taskID, values: Dictionary(uniqueKeysWithValues: fields.map { ($0.key.rawValue, $0.value) }), verifyModel: verifyModel)
    }
}

public enum AgentSignInCancelTag: TaskOperationTag { public static let operation = AppOperation.agentSignInCancel }
public typealias AgentSignInCancelRequest = TaskCancel<AgentSignInCancelTag>

public struct AgentSignOutRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentSignOut
    public var provider: AgentProvider
    public init(provider: AgentProvider) {
        self.provider = provider
    }
}

/// Probes submitted endpoint values without saving them, so a form can test before it commits.
public struct AgentConnectionTestRequest: OperationRequest {
    public typealias Response = AgentConnectionTestResponse
    public static let operation = AppOperation.agentConnectionTest
    public var provider: AgentProvider
    public var values: [String: String]
    public init(provider: AgentProvider, values: [String: String]) {
        self.provider = provider; self.values = values
    }
}

public struct AgentConnectionTestResponse: Codable, Sendable, Equatable {
    public var succeeded: Bool
    /// Locally generated explanation only; upstream error bodies are never returned.
    public var message: String?
    public var model: String?
    public var latencyMilliseconds: Int?
    /// The API format that actually answered, which may differ from the one the form chose.
    public var format: String?
    public init(succeeded: Bool, message: String? = nil, model: String? = nil, latencyMilliseconds: Int? = nil, format: String? = nil) {
        self.succeeded = succeeded; self.message = message; self.model = model
        self.latencyMilliseconds = latencyMilliseconds; self.format = format
    }
}

public extension ApelinService {
    func agentAccountList() async throws -> AgentAccountListResponse {
        try await send(AgentAccountListRequest())
    }

    func agentAPIConfiguration(provider: AgentProvider) async throws -> AgentAPIConfigurationResponse {
        try await send(AgentAPIConfigurationRequest(provider: provider))
    }

    func agentModelList(provider: AgentProvider, candidateValues: [AgentSignInField: String]? = nil, limitsFor: [String]? = nil) async throws -> AgentModelListResponse {
        let values = candidateValues?.reduce(into: [String: String]()) { $0[$1.key.rawValue] = $1.value }
        return try await send(AgentModelListRequest(provider: provider, candidateValues: values, limitsFor: limitsFor))
    }

    func agentModelActivate(provider: AgentProvider, models: [String]) async throws -> TaskHandle {
        try await send(AgentModelActivateRequest(provider: provider, models: models))
    }

    func agentSignIn(provider: AgentProvider, method: AgentSignInMethod? = nil) async throws -> TaskHandle {
        try await send(AgentSignInRequest(provider: provider, method: method))
    }

    func agentSignInRespond(taskID: TaskID, fields: [AgentSignInField: String], verifyModel: Bool? = nil) async throws {
        _ = try await send(AgentSignInRespondRequest(taskID: taskID, fields: fields, verifyModel: verifyModel))
    }

    func agentSignInCancel(taskID: TaskID) async throws {
        _ = try await send(AgentSignInCancelRequest(taskID: taskID))
    }

    func agentSignOut(provider: AgentProvider) async throws {
        _ = try await send(AgentSignOutRequest(provider: provider))
    }

    func agentConnectionTest(provider: AgentProvider, values: [String: String]) async throws -> AgentConnectionTestResponse {
        try await send(AgentConnectionTestRequest(provider: provider, values: values))
    }

    func agentConnectionTest(provider: AgentProvider, fields: [AgentSignInField: String]) async throws -> AgentConnectionTestResponse {
        try await agentConnectionTest(provider: provider, values: Dictionary(uniqueKeysWithValues: fields.map { ($0.key.rawValue, $0.value) }))
    }
}
