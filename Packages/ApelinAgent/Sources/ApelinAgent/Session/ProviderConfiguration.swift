import ApelinProtocol
import Foundation
import KWWKAI

/// Model selection for a session. Credentials live in `CredentialSource` keyed by kwwk store ID.
enum ProviderConfiguration: Sendable, Hashable, Codable {
    case anthropic(model: String, oauth: Bool = false)
    case openAICompatible(model: String)
    case githubCopilot(model: String)
    case stored(storeID: String, model: String?)
    case registered(Model)

    var storeID: String? {
        switch self {
        case let .anthropic(_, oauth): oauth ? CredentialProviderID.anthropicOAuth : CredentialProviderID.anthropicAPIKey
        case .openAICompatible: CredentialProviderID.openAICompatible
        case .githubCopilot: CredentialProviderID.githubCopilot
        case let .stored(storeID, _): storeID
        case .registered: nil
        }
    }

    var modelID: String? {
        switch self {
        case let .anthropic(model, _), let .openAICompatible(model), let .githubCopilot(model): model
        case let .stored(_, model): model
        case let .registered(model): model.id
        }
    }
}

enum ProviderResolutionError: Error, Equatable, LocalizedError {
    case missingCredentials(String)
    case unresolved(message: String, reason: ApelinError.Reason?)

    var errorDescription: String? {
        switch self {
        case let .missingCredentials(id): "No saved sign-in for \(id). Sign in again in Apelin."
        case let .unresolved(message, _): message
        }
    }
}

struct ResolvedProvider: Sendable {
    var model: Model
    var authResolver: (@Sendable (Model, String?) async throws -> ResolvedProviderAuth?)?
    var credentials: OAuthCredentials?
}

enum ProviderResolver {
    /// Bounds token exchange/renewal so an unresponsive provider does not stall open for kwwk's 5-minute default.
    static let exchangeWait: Duration = .seconds(20)

    static func resolve(_ configuration: ProviderConfiguration, credentials: any CredentialSource, network: NetworkPath = .system, wait: Duration = exchangeWait) async throws -> ResolvedProvider {
        let stored = try await storedCredentials(configuration, in: credentials)
        guard let storeID = configuration.storeID else {
            guard case let .registered(model) = configuration else { preconditionFailure("unreachable") }
            return ResolvedProvider(model: model, authResolver: nil)
        }
        // In-memory refreshers only; Kimi's identity avoids reading ~/.kwwk.
        let manager = OAuthManager(source: credentials, providers: KimiIdentity.refreshers())
        let modelID = configuration.modelID
        let resolved: ResolvedAuth?
        do {
            resolved = try await Deadline.within(wait) { try await ProviderRegistration.resolve(storeID: storeID, manager: manager, modelOverride: modelID) }
        } catch is Deadline.Exceeded {
            throw ProviderResolutionError.unresolved(message: "The model provider did not answer in time.", reason: network.isSatisfied() ? .timeout : .offline)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ProviderResolutionError.unresolved(message: ErrorDescription.localized(error.localizedDescription), reason: FailureReason.of(error, hasRoute: network.isSatisfied()))
        }
        guard let resolved else { throw ProviderResolutionError.missingCredentials(storeID) }
        return ResolvedProvider(model: resolved.model, authResolver: resolved.authResolver, credentials: stored)
    }

    static func storedCredentials(_ configuration: ProviderConfiguration, in credentials: any CredentialSource) async throws -> OAuthCredentials? {
        guard let storeID = configuration.storeID else { return nil }
        guard let stored = try await credentials.credentials(for: storeID) else { throw ProviderResolutionError.missingCredentials(storeID) }
        return stored
    }
}

/// Shared provider registration for account verification and sessions (adds DeepSeek & numbered OpenAI-compatible endpoints).
enum ProviderRegistration {
    static func resolve(storeID: String, manager: OAuthManager, modelOverride: String? = nil) async throws -> ResolvedAuth? {
        guard let credentials = try await manager.credentials(for: storeID) else { return nil }
        if storeID == CredentialProviderID.deepSeek {
            let id = modelOverride ?? DeepSeekProvider.extra("defaultModel", in: credentials) ?? DeepSeekProvider.defaultModel
            let base = DeepSeekProvider.extra("baseUrl", in: credentials) ?? DeepSeekProvider.baseURL
            let model = DeepSeekProvider.applyingCatalog(to: Model(id: id, api: "openai-completions", provider: "deepseek", baseURL: base))
            await APIRegistry.shared.register(OpenAICompletionsProvider(), scope: model.provider)
            return ResolvedAuth(model: model, modelLabel: "\(model.name) from DeepSeek", authResolver: { _, _ in ResolvedProviderAuth(token: credentials.access, scheme: .bearer) })
        }
        let registered: ResolvedAuth? = if CredentialProviderID.endpointNumber(storeID) != nil {
            // Register numbered endpoints through kwwk's single openai-compatible slot; bind key below.
            try await registerStored(
                storeId: CredentialProviderID.openAICompatible,
                manager: OAuthManager(source: DeliveredCredentialSource([CredentialProviderID.openAICompatible: credentials])),
                modelOverride: modelOverride,
            )
        } else {
            try await registerStored(storeId: storeID, manager: manager, modelOverride: modelOverride)
        }
        guard let resolved = registered else { return nil }
        guard CredentialProviderID.isOpenAICompatible(storeID) else { return resolved }
        // Bind the key per resolution so concurrent verifications cannot clobber the shared transport's key.
        var model = DeepSeekProvider.isOfficial(credentials) ? DeepSeekProvider.applyingCatalog(to: resolved.model) : resolved.model
        if CredentialProviderID.isOpenAICompatible(storeID), model.api != "openai-responses" {
            model.api = "openai-completions"
        }
        if CredentialProviderID.isOpenAICompatible(storeID), DeepSeekProvider.extra("apiFormat", in: credentials) == "responses" {
            model.api = "openai-responses"
        }
        let extraHeaders = DeepSeekProvider.extra("headers", in: credentials).flatMap { raw -> [String: String]? in
            guard let data = raw.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode([String: String].self, from: data)
        } ?? [:]
        var headers = model.headers ?? [:]
        headers.merge(extraHeaders) { _, custom in custom }
        if let userAgent = DeepSeekProvider.extra("userAgent", in: credentials) { headers["User-Agent"] = userAgent }
        model.headers = headers
        let keys = RelayKeyPool.keys(primary: credentials.access, relayRaw: DeepSeekProvider.extra(AgentSignInField.relayAccounts.rawValue, in: credentials))
        if keys.count > 1 {
            let pool = RelayKeyPool.pool(for: storeID, keys: keys)
            return ResolvedAuth(
                model: model,
                modelLabel: resolved.modelLabel,
                authResolver: { _, _ in ResolvedProviderAuth(token: pool.next(), scheme: .bearer) },
                providerSlots: resolved.providerSlots,
                authResolvers: resolved.authResolvers,
            )
        }
        return ResolvedAuth(
            model: model,
            modelLabel: resolved.modelLabel,
            authResolver: { _, _ in ResolvedProviderAuth(token: keys.first ?? credentials.access, scheme: .bearer) },
            providerSlots: resolved.providerSlots,
            authResolvers: resolved.authResolvers,
        )
    }
}

/// Rotates the enabled keys of one endpoint so an exhausted key does not stall every request.
final class RelayKeyPool: @unchecked Sendable {
    private let lock = NSLock()
    let keys: [String]
    private var index = 0

    private init(keys: [String]) { self.keys = keys }

    func next() -> String {
        lock.withLock {
            defer { index = (index + 1) % max(keys.count, 1) }
            return keys.indices.contains(index) ? keys[index] : keys.first ?? ""
        }
    }

    nonisolated(unsafe) private static var pools: [String: RelayKeyPool] = [:]
    private static let poolLock = NSLock()

    static func pool(for storeID: String, keys: [String]) -> RelayKeyPool {
        poolLock.withLock {
            if let existing = pools[storeID], existing.keys == keys { return existing }
            let pool = RelayKeyPool(keys: keys)
            pools[storeID] = pool
            return pool
        }
    }


    /// Primary key first, then each enabled relay key, without duplicates.
    static func keys(primary: String, relayRaw: String?) -> [String] {
        var list = [primary]
        if let relayRaw, let data = relayRaw.data(using: .utf8),
           let rows = try? JSONDecoder().decode([AgentRelayAccount].self, from: data) {
            for row in rows where row.enabled {
                if let key = row.apiKey, !key.isEmpty, !list.contains(key) { list.append(key) }
            }
        }
        return list.filter { !$0.isEmpty }
    }
}

enum DeepSeekProvider {
    static let baseURL = "https://api.deepseek.com"
    static let defaultModel = "deepseek-flash"

    static func isOfficial(_ credentials: OAuthCredentials) -> Bool {
        extra("baseUrl", in: credentials).flatMap { URLComponents(string: $0)?.host?.lowercased() } == "api.deepseek.com"
    }

    /// Inherits Flash catalog capabilities for documented aliases while preserving the original wire ID and transport fields.
    static func applyingCatalog(to original: Model) -> Model {
        let catalogID = ["deepseek-v4-flash", "deepseek-v4-flash-vision-exp"].contains(original.id) ? defaultModel : original.id
        guard var model = ModelsCatalog.model(provider: "deepseek", id: catalogID) else { return original }
        model.id = original.id
        model.api = original.api
        model.provider = original.provider
        model.baseURL = original.baseURL
        model.headers = original.headers
        return model
    }

    static func extra(_ key: String, in credentials: OAuthCredentials) -> String? {
        guard case let .string(value)? = credentials.extras[key], !value.isEmpty else { return nil }
        return value
    }
}
