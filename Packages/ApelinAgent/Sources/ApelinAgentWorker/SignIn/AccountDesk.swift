import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI

struct SignInReporter: Sendable {
    var emit: @Sendable (TaskID, String, ApelinCore.JSONValue?) -> Void
    var finish: @Sendable (TaskID, TaskState, String?) -> Void
}

extension SignInReporter {
    init(context: WorkerContext) {
        self.init(emit: { context.emit($0, $1, $2) }, finish: { context.finish($0, $1, message: $2) })
    }
}

/// Manages sign-ins, account listings, and API-key verification for the `credential-import` worker instance.
actor AccountDesk {
    private let store: any CredentialSource
    private let login: SignInLogin
    private let listener: OAuthLoopbackFactory
    private let timeoutSeconds: Double
    private let verifyKey: @Sendable (AgentProvider, OAuthCredentials, String?) async throws -> Void
    private var keyVerification: (run: SignInRun, task: Task<Void, Error>)?, running: SignInRun?, retiredSignInsLookedFor = false

    init(
        store: any CredentialSource, login: @escaping SignInLogin = KWWKSignIn.login,
        listener: @escaping OAuthLoopbackFactory = AccountDesk.nioListener,
        timeoutSeconds: Double = Double(AgentSignInRequest.timeoutSeconds),
        verifyKey: @escaping @Sendable (AgentProvider, OAuthCredentials, String?) async throws -> Void = ProviderKeyVerification.verify,
    ) {
        self.store = store; self.login = login; self.listener = listener; self.timeoutSeconds = timeoutSeconds; self.verifyKey = verifyKey
    }

    static let nioListener: OAuthLoopbackFactory = { host, port, path in
        try OAuthCallbackServer(port: port, path: path, successHTML: PasteableLoopback.successPage, errorHTML: PasteableLoopback.errorPage, redirectHost: host, surfacesProviderErrors: true)
    }

    // MARK: - Accounts

    func list() async -> AgentAccountListResponse {
        await forgetRetiredSignIns()
        let stored = await Set(store.providerIds())
        var accounts: [AgentAccount] = []
        for listed in AgentProvider.signInOrder {
            for provider in Self.listed(listed, stored: stored) {
                let others = Array(provider.signInMethods.dropFirst())
                var account = AgentAccount(provider: provider, method: provider.signInMethod, alternativeMethods: others.isEmpty ? nil : others, signedIn: stored.contains(provider.storeID))
                // An undecodable item stays marked signed in so Sign Out can remove it.
                if account.signedIn, let credentials = try? await store.credentials(for: provider.storeID) {
                    account.account = Self.accountLabel(provider, credentials)
                    account.displayName = Self.extra("displayName", in: credentials)
                    account.group = Self.extra("group", in: credentials)
                    account.color = Self.extra("color", in: credentials)
                    account.apiFormat = Self.extra("apiFormat", in: credentials)
                    account.expiresAt = Self.lapses(credentials)
                    account.models = ProviderModels.list(provider, credentials: credentials)
                    account.reasoningEfforts = ProviderModels.reasoningEfforts(provider, credentials: credentials)
                    account.serviceTiers = ProviderModels.serviceTiers(provider, credentials: credentials)
                    account.usesAPIKey = ProviderModels.usesAPIKey(provider, credentials: credentials) ? true : nil
                    if provider.kind == .openAICompatible {
                        account.balanceEnabled = Self.extra("balanceEnabled", in: credentials).map { $0 != "0" }
                        account.balanceProtocol = Self.extra("balanceProtocol", in: credentials)
                        account.refreshMinutes = Self.extra("refreshMinutes", in: credentials).flatMap { Int($0) }
                        account.warnThreshold = Self.extra("warnThreshold", in: credentials)
                        account.relayAccounts = Self.relayAccounts(in: credentials)
                    }
                }
                accounts.append(account)
            }
        }
        return AgentAccountListResponse(accounts: accounts)
    }

    func forgetRetiredSignIns() async {
        guard !retiredSignInsLookedFor else { return }
        retiredSignInsLookedFor = true
        let stored = await Set(store.providerIds())
        var allRemoved = true
        for retired in AgentProvider.retired where stored.contains(retired.storeID) {
            do {
                try await store.remove(retired.storeID)
                NSLog("apelin-agent: removed the saved sign-in of %@, a provider Apelin no longer offers", retired.storeID)
            } catch {
                allRemoved = false
                NSLog("apelin-agent: could not remove the saved sign-in of %@, a provider Apelin no longer offers: %@", retired.storeID, error.localizedDescription)
            }
        }
        if !allRemoved {
            retiredSignInsLookedFor = false
        }
    }

    /// Lists every signed-in OpenAI-compatible endpoint in number order plus one free slot to add (#60).
    static func listed(_ provider: AgentProvider, stored: Set<String>) -> [AgentProvider] {
        guard provider == .openAICompatible else { return [provider] }
        let numbers = stored.compactMap(CredentialProviderID.endpointNumber).sorted()
        var endpoints = numbers.map(AgentProvider.openAICompatibleEndpoint)
        if stored.contains(provider.storeID) {
            endpoints.insert(provider, at: 0)
            if let free = AgentProvider.endpointNumbers.first(where: { !numbers.contains($0) }) {
                endpoints.append(.openAICompatibleEndpoint(free))
            }
        } else {
            endpoints.append(provider)
        }
        return endpoints
    }

    func apiConfiguration(for provider: AgentProvider) async throws -> AgentAPIConfigurationResponse {
        guard let credentials = try await store.credentials(for: provider.storeID) else { throw ApelinError(.notFound, "No saved API configuration was found. Sign in to the provider first.") }
        guard ProviderModels.usesAPIKey(provider, credentials: credentials) else { throw ApelinError(.denied, "This account does not use an editable API key.") }
        var values: [String: String] = [:]
        for field in provider.keyFields {
            if field.field == .apiKey {
                values[field.field.rawValue] = credentials.access
            } else if case let .string(value)? = credentials.extras[field.field.rawValue] {
                values[field.field.rawValue] = value
            } else if let value = field.defaultValue {
                values[field.field.rawValue] = value
            }
        }
        if CredentialProviderID.isOpenAICompatible(provider.storeID) {
            for field in ["apiFormat", "userAgent", "headers", "balanceEnabled", "balanceProtocol", "refreshMinutes", "warnThreshold"] {
                if case let .string(value)? = credentials.extras[field], !value.isEmpty { values[field] = value }
            }
            if let stored = Self.relayAccounts(in: credentials) {
                values[AgentSignInField.relayAccounts.rawValue] = (try? JSONEncoder().encode(stored))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            }
        }
        return AgentAPIConfigurationResponse(values: values)
    }

    /// Credentials stay in the worker. Unsupported providers do not even read the store.
    func balance(for provider: AgentProvider, fetch: ProviderBalance.Fetch = ProviderBalance.fetch) async -> AgentBalanceResponse {
        if provider.kind == .openAICompatible {
            do {
                guard let credentials = try await store.credentials(for: provider.storeID) else {
                    return AgentBalanceResponse(provider: provider, status: .notSignedIn)
                }
                let base = Self.extra(AgentSignInField.baseURL.rawValue, in: credentials) ?? ""
                let hint = Self.extra(AgentSignInField.balanceProtocol.rawValue, in: credentials)
                return await ProviderBalance.query(provider: provider, base: base, key: credentials.access, protocolHint: hint, fetch: fetch)
            } catch {
                return AgentBalanceResponse(provider: provider, status: .unavailable, message: "Unable to read the saved account. Sign in again and retry.")
            }
        }
        guard ProviderBalance.endpoint(provider) != nil else {
            return AgentBalanceResponse(provider: provider, status: .unsupported, message: "No verified official balance API is supported for this provider.")
        }
        do {
            guard let credentials = try await store.credentials(for: provider.storeID) else {
                return AgentBalanceResponse(provider: provider, status: .notSignedIn)
            }
            return await ProviderBalance.query(provider, credentials: credentials, fetch: fetch)
        } catch {
            return AgentBalanceResponse(provider: provider, status: .unavailable, message: "Unable to read the saved account. Sign in again and retry.")
        }
    }

    func signOut(_ provider: AgentProvider) async throws {
        do { try await store.remove(provider.storeID) }
        catch { throw ApelinError(.internal, "Unable to remove the saved sign-in: \(error.localizedDescription). Try again.") }
    }

    /// Probes proposed endpoint values without saving them. Uses the first enabled relay key,
    /// then the primary key, and reports only a local verdict.
    func connectionTest(_ request: AgentConnectionTestRequest) async -> AgentConnectionTestResponse {
        let provider = request.provider
        guard provider.kind == .openAICompatible else {
            return AgentConnectionTestResponse(succeeded: false, message: "Connection tests are available for OpenAI-compatible endpoints.")
        }
        var values: [AgentSignInField: String] = [:]
        for (key, value) in request.values {
            if let field = AgentSignInField(rawValue: key) { values[field] = value }
        }
        var keys: [String] = []
        if let raw = values[.relayAccounts], let data = raw.data(using: .utf8),
           let rows = try? JSONDecoder().decode([AgentRelayAccount].self, from: data) {
            keys += rows.filter(\.enabled).compactMap { $0.apiKey.flatMap { Self.isValidKey($0) ? $0 : nil } }
        }
        let submitted = (values[.apiKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isValidKey(submitted) { keys.append(submitted) }
        if keys.isEmpty, let stored = try? await store.credentials(for: provider.storeID) {
            keys.append(stored.access)
        }
        guard let base = values[.baseURL]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !base.isEmpty, let parts = URLComponents(string: base), parts.host?.isEmpty == false,
              ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            return AgentConnectionTestResponse(succeeded: false, message: "Enter a valid HTTP or HTTPS address.")
        }
        guard let key = keys.first else {
            return AgentConnectionTestResponse(succeeded: false, message: "Enter an API key before testing this endpoint.")
        }
        let model = (values[.defaultModel] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let format = values[.apiFormat] == "responses" ? "responses" : "chat-completions"
        guard let endpoints = Self.connectionEndpoints(baseURL: base, format: format) else {
            return AgentConnectionTestResponse(succeeded: false, message: "Enter a valid HTTP or HTTPS address.")
        }
        let started = Date()
        let alternateFormat = format == "responses" ? "chat-completions" : "responses"
        let alternate = Self.connectionEndpoints(baseURL: base, format: alternateFormat).map {
            (format: alternateFormat, endpoint: $0.completion)
        }
        let result = await ProviderConnectionTest.probe(
            endpoint: endpoints.completion, modelsEndpoint: endpoints.models, key: key,
            model: model.isEmpty ? nil : model,
            format: format, headers: values[.headers], userAgent: values[.userAgent],
            alternate: alternate,
        )
        var response = result
        response.latencyMilliseconds = Int(Date().timeIntervalSince(started) * 1000)
        return response
    }

    static func connectionEndpoints(baseURL: String, format: String) -> (completion: URL, models: URL)? {
        guard var components = URLComponents(string: baseURL),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              components.host?.isEmpty == false, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        let route = format == "responses" ? "responses" : "chat/completions"
        var prefix = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Accept either a base URL (`https://host` or `/v1`) or a full endpoint URL.
        for suffix in ["chat/completions", "responses"] where prefix == suffix || prefix.hasSuffix("/" + suffix) {
            prefix = String(prefix.dropLast(suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            break
        }
        if prefix.isEmpty { prefix = "v1" }
        components.path = "/" + prefix + "/" + route
        var models = components
        models.path = "/" + prefix + "/models"
        guard let completionURL = components.url, let modelsURL = models.url else { return nil }
        return (completionURL, modelsURL)
    }

    private static func extra(_ key: String, in credentials: OAuthCredentials) -> String? {
        guard case let .string(value)? = credentials.extras[key], !value.isEmpty else { return nil }
        return value
    }

    /// Stored relay account names and states only; keys never leave the worker.
    private static func relayAccounts(in credentials: OAuthCredentials) -> [AgentRelayAccount]? {
        guard case let .string(raw)? = credentials.extras[AgentSignInField.relayAccounts.rawValue],
              let data = raw.data(using: .utf8),
              let stored = try? JSONDecoder().decode([StoredRelayAccount].self, from: data), !stored.isEmpty else { return nil }
        return Array(stored.prefix(64)).map { AgentRelayAccount(id: $0.id, name: $0.name, enabled: $0.enabled) }
    }

    struct StoredRelayAccount: Codable, Sendable, Equatable {
        var id: String
        var name: String
        var enabled: Bool
        var apiKey: String
    }

    /// Merges submitted relay rows with the keys already on disk, matching by id.
    static func mergedRelayAccounts(_ submitted: [AgentRelayAccount], existing: [StoredRelayAccount]) -> [StoredRelayAccount]? {
        guard submitted.count <= 64 else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        var seen = Set<String>()
        var merged: [StoredRelayAccount] = []
        for row in submitted {
            let id = row.id.isEmpty ? UUID().uuidString : row.id
            guard !seen.contains(id), id.count <= 64, row.name.count <= 64 else { return nil }
            let key = (row.apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                guard key.count <= 4096, !key.unicodeScalars.contains(where: isSpaceOrControl) else { return nil }
            }
            let resolved = key.isEmpty ? byID[id]?.apiKey : key
            guard let resolved, !resolved.isEmpty else { return nil }
            seen.insert(id)
            merged.append(StoredRelayAccount(id: id, name: row.name, enabled: row.enabled, apiKey: resolved))
        }
        guard merged.isEmpty || merged.contains(where: \.enabled) else { return nil }
        return merged
    }

    private static func accountLabel(_ provider: AgentProvider, _ credentials: OAuthCredentials) -> String? {
        if case let .string(base)? = credentials.extras[AgentSignInField.baseURL.rawValue], let host = URLComponents(string: base)?.host {
            return host
        }
        guard provider.signInMethod == .apiKey, let base = provider.keyFields.first(where: { $0.field == .baseURL })?.defaultValue else { return nil }
        return URLComponents(string: base)?.host
    }

    static func lapses(_ credentials: OAuthCredentials) -> Date? {
        credentials.refresh.isEmpty && credentials.expires != .max ? Date(timeIntervalSince1970: Double(credentials.expires) / 1000) : nil
    }

    // MARK: - Signing in

    func start(_ request: AgentSignInRequest, taskID: TaskID, reporter: SignInReporter) async throws {
        let method = request.method ?? request.provider.signInMethod
        guard request.provider.signInMethods.contains(method) else {
            throw ApelinError(.badRequest, "\(request.provider.rawValue) does not support \(method.rawValue) sign-in. Choose another method.")
        }
        await stopRunning()
        let run = SignInRun(taskID: taskID, provider: request.provider, method: method)
        running = run
        run.work = Task { [weak self] in await self?.perform(run, reporter: reporter) }
    }

    func cancel(_ taskID: TaskID) -> Bool {
        guard let running, running.taskID == taskID else { return false }
        keyVerification?.task.cancel(); running.cancel()
        return true
    }

    func respond(_ request: AgentSignInRespondRequest) async throws {
        guard let run = running, run.taskID == request.taskID else { throw ApelinError(.notFound, "Sign-in \(request.taskID) is no longer waiting for a response. Start signing in again.") }
        var values: [AgentSignInField: String] = [:]
        for (key, value) in request.values {
            guard let field = AgentSignInField(rawValue: key) else { throw ApelinError(.badRequest, "\(key) is not a sign-in field") }
            values[field] = value
        }
        switch run.method {
        case .deviceCode: throw ApelinError(.badRequest, "Complete sign-in on the provider’s website. No response is needed in Apelin.")
        case .browser:
            guard values.count == 1, let text = values[.callbackURL] else { throw ApelinError(.badRequest, "a browser sign-in takes only \(AgentSignInField.callbackURL.rawValue)") }
            guard let loopback = run.loopback else { throw ApelinError(.conflict, "\(run.provider.rawValue) is not waiting for a pasted address") }
            try loopback.paste(text)
        case .apiKey:
            guard keyVerification == nil else { throw ApelinError(.conflict, "Provider verification is already running.") }
            let accepted = try Self.validated(values, for: run.provider, requiresDefaultModel: request.verifyModel != false)
            guard request.verifyModel != false else { try run.deliver(accepted); return }
            let credentials = Self.apiKeyCredentials(accepted)
            let work = Task { try await verifyKey(run.provider, credentials, nil) }
            keyVerification = (run, work)
            defer {
                if keyVerification?.run === run {
                    keyVerification = nil
                }
            }
            try await work.value
            guard running === run, !run.isCancelled else { throw CancellationError() }
            try run.deliver(accepted)
        }
    }

    func models(
        for provider: AgentProvider, candidateValues: [String: String]? = nil, limitsFor asked: [String] = []
    ) async throws -> AgentModelListResponse {
        let credentials: OAuthCredentials
        if let candidateValues {
            credentials = try Self.discoveryCredentials(candidateValues, for: provider)
        } else {
            guard let stored = try await store.credentials(for: provider.storeID) else {
                throw ApelinError(.notFound, "Sign in to the provider first.")
            }
            credentials = stored
        }
        let models = try await ProviderModels.fetch(provider, credentials: credentials)
        guard ProviderModels.usesAPIKey(provider, credentials: credentials) else { return AgentModelListResponse(models: models) }
        return await AgentModelListResponse(models: models, limits: ProviderModels.automaticLimits(provider, credentials: credentials, models: models + asked.prefix(AgentModelListRequest.maximumLimitsAsked)))
    }

    /// Keeps only what a model-list request actually needs, so presentation fields
    /// (name, colour, group, balance settings) can never block discovery.
    static func discoveryCredentials(_ values: [String: String], for provider: AgentProvider) throws -> OAuthCredentials {
        var submitted: [AgentSignInField: String] = [:]
        for (key, value) in values {
            guard let field = AgentSignInField(rawValue: key) else {
                throw ApelinError(.badRequest, "\(key) is not a sign-in field")
            }
            submitted[field] = value
        }
        func trimmed(_ field: AgentSignInField) -> String {
            (submitted[field] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let key = trimmed(.apiKey)
        if key.isEmpty, provider.kind == .openAICompatible,
           let raw = submitted[.relayAccounts], let data = raw.data(using: .utf8),
           let rows = try? JSONDecoder().decode([AgentRelayAccount].self, from: data),
           let relayed = rows.first(where: { $0.enabled && isValidKey(($0.apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) }) {
            // A relay list is enough to ask the endpoint for its catalogue.
            return try discoveryCredentials(
                values.filter { $0.key != AgentSignInField.relayAccounts.rawValue }
                    .merging([AgentSignInField.apiKey.rawValue: relayed.apiKey ?? ""]) { _, new in new },
                for: provider,
            )
        }
        guard !key.isEmpty else { throw ApelinError(.badRequest, missing(.apiKey)) }
        guard isValidKey(key) else { throw ApelinError(.badRequest, "Enter a valid API key without spaces or line breaks.") }

        let address = trimmed(.baseURL)
        guard !address.isEmpty else { throw ApelinError(.badRequest, missing(.baseURL)) }
        guard address.count <= 2048, let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { throw ApelinError(.badRequest, "Enter a valid HTTP or HTTPS address.") }

        var credentials = OAuthCredentials(access: key, refresh: "", expires: .max)
        credentials.extras[AgentSignInField.baseURL.rawValue] = .string(address)
        let format = trimmed(.apiFormat)
        if !format.isEmpty {
            guard ["chat-completions", "responses"].contains(format) else {
                throw ApelinError(.badRequest, "Choose Chat Completions or Responses API.")
            }
            credentials.extras[AgentSignInField.apiFormat.rawValue] = .string(format)
        }
        let userAgent = trimmed(.userAgent)
        if !userAgent.isEmpty {
            guard userAgent.count <= 256, !userAgent.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ApelinError(.badRequest, "Enter a valid User-Agent.")
            }
            credentials.extras[AgentSignInField.userAgent.rawValue] = .string(userAgent)
        }
        let headers = trimmed(.headers)
        if !headers.isEmpty {
            guard headers.utf8.count <= 16_384, validHeaders(headers) else {
                throw ApelinError(.badRequest, "Enter request headers as a JSON object of string values.")
            }
            credentials.extras[AgentSignInField.headers.rawValue] = .string(headers)
        }
        return credentials
    }

    func activateModels(_ request: AgentModelActivateRequest, taskID: TaskID, reporter: SignInReporter) async throws {
        guard !request.models.isEmpty, request.models.count <= 64, request.models.allSatisfy({ !$0.isEmpty && $0.count <= 256 && !$0.contains(where: \.isNewline) }) else {
            throw ApelinError(.badRequest, "Select between 1 and 64 valid model IDs.")
        }
        guard let credentials = try await store.credentials(for: request.provider.storeID) else { throw ApelinError(.notFound, "Sign in to the provider first.") }
        let usesAPIKey = ProviderModels.usesAPIKey(request.provider, credentials: credentials)
        guard usesAPIKey || request.provider == .githubCopilot else { throw ApelinError(.badRequest, "This OAuth provider does not require model verification.") }
        await stopRunning()
        let run = SignInRun(taskID: taskID, provider: request.provider, method: .apiKey)
        running = run
        run.work = Task { [weak self, verifyKey] in
            var currentModel = ""
            do {
                for model in request.models {
                    currentModel = model
                    try Task.checkCancellation()
                    if usesAPIKey {
                        try await verifyKey(request.provider, credentials, model)
                    } else {
                        try await KWWKSignIn.enableCopilotModels(credentials, models: [model])
                    }
                    try Task.checkCancellation()
                    reporter.emit(taskID, "modelVerified", .object(["model": .string(model)]))
                }
                reporter.finish(taskID, .succeeded, nil)
            } catch {
                reporter.finish(taskID, run.isCancelled ? .cancelled : .failed, run.isCancelled ? nil : "Unable to verify model \(currentModel). Check the model ID and provider access, then try again.")
            }
            await self?.clear(run)
        }
    }

    private func clear(_ run: SignInRun) {
        if running === run {
            running = nil
        }
    }

    private func stopRunning() async {
        guard let previous = running else { return }
        previous.cancel()
        if let verification = keyVerification {
            verification.task.cancel(); _ = await verification.task.result
        }
        await previous.work?.value
    }

    /// Validates submitted key fields without echoing user input in errors.
    static func validated(_ values: [AgentSignInField: String], for provider: AgentProvider, requiresDefaultModel: Bool = true) throws -> [AgentSignInField: String] {
        var values = values
        if let raw = values.removeValue(forKey: .relayAccounts) {
            guard provider.kind == .openAICompatible else { throw ApelinError(.badRequest, "\(provider.rawValue) has no relay accounts") }
            guard let data = raw.data(using: .utf8),
                  let rows = try? JSONDecoder().decode([AgentRelayAccount].self, from: data),
                  rows.count <= 64, rows.isEmpty || rows.contains(where: \.enabled) else {
                throw ApelinError(.badRequest, "Invalid relay account configuration. Saved accounts have not been changed.")
            }
            guard rows.allSatisfy({ !$0.name.isEmpty && $0.name.count <= 64 && $0.name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) } }) else {
                throw ApelinError(.badRequest, "Enter an account name and a valid API key.")
            }
            guard rows.allSatisfy({ ($0.apiKey ?? "").isEmpty || Self.isValidKey($0.apiKey ?? "") }) else {
                throw ApelinError(.badRequest, "Enter an account name and a valid API key.")
            }
            values[.relayAccounts] = raw
        }
        var fields = provider.keyFields
        if provider.kind == .openAICompatible {
            for extra in [AgentSignInField.relayAccounts, .balanceEnabled, .balanceProtocol, .refreshMinutes, .warnThreshold]
            where !fields.contains(where: { $0.field == extra }) {
                fields.append(KeyField(field: extra, required: false, defaultValue: nil, placeholder: nil))
            }
        }
        for field in values.keys where !fields.contains(where: { $0.field == field }) {
            throw ApelinError(.badRequest, "\(provider.rawValue) does not ask for \(field.rawValue)")
        }
        var accepted: [AgentSignInField: String] = [:]
        for field in fields {
            var value = (values[field.field] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty {
                // Presentation rows (a name, a colour, a group, a format switch) can be
                // hidden by the editor that sends this form, so a blank one is defaulted
                // here instead of refusing a configuration the user could not complete.
                switch field.field {
                case .apiFormat:
                    accepted[field.field] = "chat-completions"
                case .color:
                    accepted[field.field] = "blue"
                case .displayName, .group, .userAgent, .headers:
                    break
                default:
                    if field.required, field.field != .defaultModel || requiresDefaultModel {
                        throw ApelinError(.badRequest, Self.missing(field.field))
                    }
                }
                continue
            }
            switch field.field {
            case .apiKey:
                guard value.count <= 4096, !value.unicodeScalars.contains(where: Self.isSpaceOrControl) else { throw ApelinError(.badRequest, "Enter a valid API key without spaces or line breaks.") }
            case .baseURL:
                guard value.count <= 2048, let url = URLComponents(string: value), let scheme = url.scheme?.lowercased(),
                      scheme == "https" || scheme == "http", url.host?.isEmpty == false, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
                else { throw ApelinError(.badRequest, "Enter a valid HTTP or HTTPS address.") }
            case .defaultModel:
                guard value.count <= 256, !value.unicodeScalars.contains(where: Self.isSpaceOrControl) else { throw ApelinError(.badRequest, "Enter a valid model ID without spaces or line breaks.") }
            case .displayName:
                // A name is a label, so it is cleaned and shortened instead of refused;
                // an unreadable one is dropped so the host can stand in for it.
                value = Self.cleanedLabel(value)
                if value.isEmpty { continue }
            case .apiFormat:
                guard ["chat-completions", "responses"].contains(value) else { throw ApelinError(.badRequest, "Choose Chat Completions or Responses API.") }
            case .userAgent:
                guard value.count <= 256, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw ApelinError(.badRequest, "Enter a valid User-Agent.") }
            case .headers:
                guard value.utf8.count <= 16_384, Self.validHeaders(value) else { throw ApelinError(.badRequest, "Enter request headers as a JSON object of string values.") }
            case .group:
                value = Self.cleanedLabel(value)
                if value.isEmpty { continue }
            case .color:
                guard ["blue", "orange", "green", "purple", "gray"].contains(value) else { throw ApelinError(.badRequest, "Choose one of the available provider colors.") }
            case .balanceEnabled:
                guard value == "0" || value == "1" else { throw ApelinError(.badRequest, "Choose whether to query this endpoint's balance.") }
            case .balanceProtocol:
                guard ["auto", "new-api", "one-api", "openrouter", "deepseek"].contains(value) else { throw ApelinError(.badRequest, "Choose a balance protocol.") }
            case .refreshMinutes:
                guard let minutes = Int(value), [5, 15, 30, 60].contains(minutes) else { throw ApelinError(.badRequest, "Choose a refresh interval between 5 minutes and 1 hour.") }
            case .warnThreshold:
                guard value.count <= 16, let number = Double(value), number >= 0 else { throw ApelinError(.badRequest, "Enter a warning threshold as a number.") }
            case .relayAccounts:
                accepted[field.field] = value
            case .callbackURL:
                throw ApelinError(.badRequest, "\(provider.rawValue) does not ask for \(field.field.rawValue)")
            }
            accepted[field.field] = value
        }
        // A custom endpoint without a name still has to be listed somewhere, so it is
        // named after its host instead of failing a save the editor could not complete.
        if provider.kind == .openAICompatible, (accepted[.displayName] ?? "").isEmpty,
           let host = accepted[.baseURL].flatMap({ URLComponents(string: $0)?.host }), !host.isEmpty {
            accepted[.displayName] = String(host.prefix(64))
        }
        return accepted
    }

    private static func missing(_ field: AgentSignInField) -> String {
        switch field {
        case .apiKey: "Enter an API key."
        case .baseURL: "Enter the endpoint address."
        case .defaultModel: "Enter a model ID."
        case .callbackURL: "Paste the address the browser opened."
        case .displayName: "Enter a provider name."
        case .apiFormat: "Choose an API format."
        case .userAgent: "Enter a User-Agent."
        case .headers: "Enter request headers as a JSON object."
        case .group: "Enter a provider group."
        case .color: "Choose a provider color."
        case .balanceEnabled: "Choose whether to query this endpoint's balance."
        case .balanceProtocol: "Choose a balance protocol."
        case .refreshMinutes: "Choose a refresh interval."
        case .warnThreshold: "Enter a warning threshold."
        case .relayAccounts: "Enter an account name and a valid API key."
        }
    }

    static func isValidKey(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 4096 && !value.unicodeScalars.contains(where: isSpaceOrControl)
    }

    /// A label without control characters, on one line and no longer than a list shows.
    static func cleanedLabel(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        return String(scalars.prefix(64)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isSpaceOrControl(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar)
    }

    private static func validHeaders(_ raw: String) -> Bool {
        guard let data = raw.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data),
              let values = object as? [String: String], values.count <= 64 else { return false }
        return values.allSatisfy { key, value in
            !key.isEmpty && key.count <= 128 && key.rangeOfCharacter(from: CharacterSet(charactersIn: ":\r\n")) == nil
                && value.count <= 2048 && !value.contains("\r") && !value.contains("\n")
        }
    }

    static func apiKeyCredentials(_ values: [AgentSignInField: String]) -> OAuthCredentials {
        var credentials = OAuthCredentials(access: values[.apiKey] ?? "", refresh: "", expires: .max)
        for field in AgentSignInField.allCases where field != .apiKey && field != .callbackURL {
            if let value = values[field], !value.isEmpty {
                credentials.extras[field.rawValue] = .string(value)
            }
        }
        return credentials
    }

    private func options(for provider: AgentProvider) async -> SignInOptions {
        guard provider == .kimiCoding || provider == .kimiCodingGlobal else { return SignInOptions() }
        return await SignInOptions(kimiIdentity: KimiIdentity.identity(recordedIn: try? store.credentials(for: provider.storeID)))
    }

    private func perform(_ run: SignInRun, reporter: SignInReporter) async {
        let taskID = run.taskID
        do {
            let options = await options(for: run.provider)
            // Not named `credentials`: Swift 6.2 resolves the closure call against the local binding.
            var signedIn = try await Deadline.within(.seconds(max(timeoutSeconds, 0))) { [self] in try await credentials(for: run, options: options, reporter: reporter) }
            if run.provider == .openRouter, run.method == .apiKey {
                signedIn.extras[ProviderModels.signInMethodExtra] = .string(run.method.rawValue)
            }
            if run.provider.kind == .openAICompatible, let raw = Self.extra(AgentSignInField.relayAccounts.rawValue, in: signedIn) {
                // persisted-read: what the form just submitted; an unreadable payload only adds no row
                let submitted = (try? JSONDecoder().decode([AgentRelayAccount].self, from: Data(raw.utf8))) ?? []
                let existing = (try? await store.credentials(for: run.provider.storeID))
                    .flatMap { $0.extras[AgentSignInField.relayAccounts.rawValue] }
                    .flatMap { value -> Data? in
                        // A non-string extra is not a stored relay list.
                        if case let .string(text) = value { return Data(text.utf8) }
                        return nil
                    }
                    // persisted-read: the stored list is merged key by key, so a bad entry keeps its saved key
                    .flatMap { try? JSONDecoder().decode([StoredRelayAccount].self, from: $0) } ?? []
                guard let merged = Self.mergedRelayAccounts(submitted, existing: existing) else {
                    throw ApelinError(.badRequest, "Invalid relay account configuration. Saved accounts have not been changed.")
                }
                signedIn.extras[AgentSignInField.relayAccounts.rawValue] = .string(
                    (try? JSONEncoder().encode(merged)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]",
                )
            }
            try Task.checkCancellation()
            do { try await store.store(signedIn, for: run.provider.storeID) }
            catch { throw ApelinError(.internal, "Unable to save your sign-in: \(error.localizedDescription). Try again.") }
            reporter.finish(taskID, .succeeded, "You are signed in.")
        } catch {
            reporter.finish(taskID, run.isCancelled ? .cancelled : Self.state(of: error), Self.message(error))
        }
        clear(run)
    }

    static func state(of error: Error) -> TaskState {
        switch error {
        case is CancellationError: .cancelled
        case let error as OAuthLoginError where error == .cancelled: .cancelled
        default: .failed
        }
    }

    static func message(_ error: Error) -> String {
        switch error {
        case is CancellationError: return "Sign-in was cancelled."
        case let error as OAuthLoginError where error == .cancelled: return "Sign-in was declined or cancelled."
        case OAuthLoginError.timedOut, is Deadline.Exceeded: return "Sign-in timed out. Try again."
        case let error as ApelinError: return error.message
        default:
            let text = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            return text.count > 300 ? String(text.prefix(300)) + "…" : text
        }
    }

    private nonisolated func credentials(for run: SignInRun, options: SignInOptions, reporter: SignInReporter) async throws -> OAuthCredentials {
        let taskID = run.taskID
        switch run.method {
        case .apiKey:
            reporter.emit(taskID, "input", .object(["fields": .array(run.provider.keyFields.map { field in
                var entry: [String: ApelinCore.JSONValue] = ["key": .string(field.field.rawValue), "required": .bool(field.required), "secure": .bool(field.secure)]
                if let value = field.defaultValue {
                    entry["defaultValue"] = .string(value)
                }
                if let value = field.placeholder {
                    entry["placeholder"] = .string(value)
                }
                return .object(entry)
            })]))
            return try await Self.apiKeyCredentials(run.waitForKeys())
        case .deviceCode, .browser:
            let listener = listener
            let callbacks = OAuthLogin.Callbacks(
                onDeviceCode: { code in
                    run.announcedDeviceCode()
                    reporter.emit(taskID, "deviceCode", .object(["code": .string(code.code), "verificationURL": .string(code.verificationURL.absoluteString), "pageHoldsCode": .bool(code.pageHoldsCode)]))
                },
                browser: SignInPresenter(signIn: run, reporter: reporter),
                loopback: { host, port, path in
                    let loopback = try PasteableLoopback(inner: listener(host, port, path))
                    run.loopback = loopback
                    return loopback
                },
            )
            return try await login(run.provider, callbacks, options)
        }
    }
}

private struct SignInPresenter: OAuthBrowserPresenter {
    let signIn: SignInRun; let reporter: SignInReporter

    func run<Outcome: Sendable>(_ url: URL, while work: @escaping @Sendable () async throws -> Outcome) async throws -> Outcome {
        if !signIn.hasAnnouncedDeviceCode {
            reporter.emit(signIn.taskID, "authorize", .object(["url": .string(url.absoluteString), "acceptsCallbackURL": .bool(signIn.loopback != nil)]))
        }
        return try await work()
    }
}

final class SignInRun: @unchecked Sendable {
    let taskID: TaskID; let provider: AgentProvider; let method: AgentSignInMethod
    var work: Task<Void, Never>?

    private let lock = NSLock()
    private var keyWaiter: CheckedContinuation<[AgentSignInField: String], Error>?, keys: [AgentSignInField: String]?, listener: PasteableLoopback?
    @objc private dynamic var cancelled = false
    @objc private dynamic var deviceCode = false

    init(taskID: TaskID, provider: AgentProvider, method: AgentSignInMethod) {
        self.taskID = taskID; self.provider = provider; self.method = method
    }

    var loopback: PasteableLoopback? {
        get { lock.withLock { listener } } set { lock.withLock { listener = newValue } }
    }

    @objc dynamic var hasAnnouncedDeviceCode: Bool {
        lock.withLock { deviceCode }
    }

    @objc dynamic var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    @objc dynamic func announcedDeviceCode() {
        lock.withLock { deviceCode = true }
    }

    @objc dynamic func cancel() {
        let waiter = lock.withLock { () -> CheckedContinuation<[AgentSignInField: String], Error>? in cancelled = true; defer { keyWaiter = nil }; return keyWaiter }
        waiter?.resume(throwing: CancellationError()); loopback?.stop(); work?.cancel()
    }

    func deliver(_ values: [AgentSignInField: String]) throws {
        let waiter = try lock.withLock { () throws -> CheckedContinuation<[AgentSignInField: String], Error>? in
            guard keys == nil, !cancelled else { throw ApelinError(.conflict, "the sign-in has its key already") }
            keys = values; defer { keyWaiter = nil }; return keyWaiter
        }
        waiter?.resume(returning: values)
    }

    func waitForKeys() async throws -> [AgentSignInField: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[AgentSignInField: String], Error>) in
                let early = lock.withLock { () -> Result<[AgentSignInField: String], Error>? in
                    if let keys {
                        return .success(keys)
                    }
                    if cancelled || Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    keyWaiter = continuation; return nil
                }
                if let early {
                    continuation.resume(with: early)
                }
            }
        } onCancel: {
            lock.withLock { () -> CheckedContinuation<[AgentSignInField: String], Error>? in defer { keyWaiter = nil }; return keyWaiter }?.resume(throwing: CancellationError())
        }
    }
}
