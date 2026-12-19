@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Network
import Testing

/// Collects request lines without capturing the stub while it is still initialising.
private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return lines
    }
}

/// A tiny HTTP stub so model discovery can be exercised without a real provider.
private final class ModelListStub: @unchecked Sendable {
    private let listener: NWListener
    private let log: RequestLog
    let port: UInt16

    init(status: Int, body: String) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let log = RequestLog()
        self.listener = listener
        self.log = log
        let (ports, ready) = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let port = listener.port { ready.yield(port.rawValue) }
                ready.finish()
            case .waiting, .failed, .cancelled: ready.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: DispatchQueue(label: "model-list-stub"))
            Self.answer(connection, status: status, body: body, log: log)
        }
        listener.start(queue: DispatchQueue(label: "model-list-stub-listener"))
        guard let port = await ports.first(where: { _ in true }) else {
            listener.cancel()
            throw CancellationError()
        }
        self.port = port
    }

    var requests: [String] {
        log.all
    }

    func stop() {
        listener.cancel()
    }

    private static func answer(
        _ connection: NWConnection, status: Int, body: String, log: RequestLog, received: Data = Data(),
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, ended, error in
            let request = received + (data ?? Data())
            guard let separator = request.range(of: Data("\r\n\r\n".utf8)) else {
                if ended || error != nil {
                    connection.cancel()
                } else {
                    answer(connection, status: status, body: body, log: log, received: request)
                }
                return
            }
            let header = String(decoding: request[..<separator.lowerBound], as: UTF8.self)
            log.append(header.components(separatedBy: "\r\n").first ?? "")
            let response = "HTTP/1.1 \(status) Stub\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

@Suite("Model discovery reads the endpoint the form describes", .serialized, .timeLimit(.minutes(1)))
struct ModelListDiscoveryTests {
    private static func credentials(_ port: UInt16, baseURL: String? = nil, format: String? = nil) -> OAuthCredentials {
        var extras: [String: KWWKAI.JSONValue] = ["baseUrl": .string(baseURL ?? "http://127.0.0.1:\(port)/v1")]
        if let format {
            extras["apiFormat"] = .string(format)
        }
        return OAuthCredentials(access: "form-key", refresh: "", expires: .max, extras: extras)
    }

    @Test
    func `discovery lists the provider's models and reports the request path`() async throws {
        let stub = try await ModelListStub(status: 200, body: #"{"object":"list","data":[{"id":"m-two"},{"id":"m-one"},{"id":"m-two"}]}"#)
        defer { stub.stop() }
        let provider = AgentProvider.openAICompatibleEndpoint(4)
        let models = try await ProviderModels.fetch(provider, credentials: Self.credentials(stub.port))
        #expect(models == ["m-one", "m-two"])
        #expect(stub.requests.first?.hasPrefix("GET /v1/models") == true)

        // A pasted full completion endpoint is reduced to the same model list path.
        for pasted in ["/v1/chat/completions", "/v1/responses", "/v1/models", "/v1"] {
            let request = try #require(ProviderModels.modelRequest(provider, credentials: Self.credentials(stub.port, baseURL: "http://127.0.0.1:\(stub.port)\(pasted)")))
            #expect(request.url?.path == "/v1/models", "\(pasted)")
        }
        let bare = try #require(ProviderModels.modelRequest(provider, credentials: Self.credentials(stub.port, baseURL: "http://127.0.0.1:\(stub.port)")))
        #expect(bare.url?.path == "/v1/models")
    }

    @Test
    func `a rejected key names the status instead of telling the user to type a model`() async throws {
        let stub = try await ModelListStub(status: 401, body: #"{"error":{"message":"bad key"}}"#)
        defer { stub.stop() }
        do {
            _ = try await ProviderModels.fetch(.openAICompatibleEndpoint(5), credentials: Self.credentials(stub.port))
            Issue.record("discovery accepted a rejected key")
        } catch let error as ApelinError {
            #expect(error.message.contains("401") && error.message.contains("API key"))
            #expect(!error.message.contains("add a model ID"))
        }
        #expect(ProviderModels.hint(for: 404).contains("model ID"))
        #expect(ProviderModels.hint(for: 429).contains("rate limiting"))
        #expect(ProviderModels.hint(for: 503).contains("server error"))
    }

    @Test
    func `presentation fields can never block model discovery`() async throws {
        let stub = try await ModelListStub(status: 200, body: #"{"data":[{"id":"m-one"}]}"#)
        defer { stub.stop() }
        let provider = AgentProvider.openAICompatibleEndpoint(7)
        // A blank name, a stale colour and a group the form has not resolved yet are all irrelevant to /models.
        let listed = try await AccountDesk(store: DeliveredCredentialSource()).models(
            for: provider,
            candidateValues: [
                "displayName": "",
                "color": "",
                "group": "\u{0}broken",
                "balanceProtocol": "",
                "refreshMinutes": "",
                "baseUrl": "http://127.0.0.1:\(stub.port)/v1",
                "apiKey": "form-key",
                "apiFormat": "",
            ],
            limitsFor: [],
        )
        #expect(listed.models == ["m-one"])

        // Missing networking values still fail, with the wording that matches the field.
        for (values, expected) in [
            (["baseUrl": "http://127.0.0.1:\(stub.port)/v1"], "Enter an API key."),
            (["apiKey": "form-key"], "Enter the endpoint address."),
            (["apiKey": "form-key", "baseUrl": "ftp://example.com"], "Enter a valid HTTP or HTTPS address."),
        ] {
            do {
                _ = try await AccountDesk.discoveryCredentials(values, for: provider)
                Issue.record("discovery accepted \(values)")
            } catch let error as ApelinError {
                #expect(error.message == expected, "\(values) said \(error.message)")
            }
        }
    }

    @Test
    func `a relay key alone is enough to ask for the catalogue`() async throws {
        let stub = try await ModelListStub(status: 200, body: #"{"data":[{"id":"relay-model"}]}"#)
        defer { stub.stop() }
        let provider = AgentProvider.openAICompatibleEndpoint(8)
        let relay = String(decoding: try JSONEncoder().encode([
            AgentRelayAccount(id: "r1", name: "Primary", apiKey: "relay-key"),
        ]), as: UTF8.self)
        let listed = try await AccountDesk(store: DeliveredCredentialSource()).models(
            for: provider,
            candidateValues: [
                "baseUrl": "http://127.0.0.1:\(stub.port)/v1",
                "relayAccounts": relay,
            ],
            limitsFor: [],
        )
        #expect(listed.models == ["relay-model"])
        #expect(stub.requests.first?.hasPrefix("GET /v1/models") == true)
    }

    @Test
    func `unsaved form values reach the worker without touching stored credentials`() async throws {
        let stub = try await ModelListStub(status: 200, body: #"{"data":[{"id":"form-only-model"}]}"#)
        defer { stub.stop() }
        let desk = AccountDesk(store: DeliveredCredentialSource())
        let provider = AgentProvider.openAICompatibleEndpoint(6)
        let listed = try await desk.models(
            for: provider,
            candidateValues: [
                "displayName": "Form Only",
                "color": "blue",
                "baseUrl": "http://127.0.0.1:\(stub.port)/v1",
                "apiKey": "form-key",
                "apiFormat": "chat-completions",
            ],
            limitsFor: [],
        )
        #expect(listed.models == ["form-only-model"])
        let source = DeliveredCredentialSource()
        let stored = await source.credentials(for: provider.storeID)
        #expect(stored == nil, "discovery must not persist the form's values")
    }
}