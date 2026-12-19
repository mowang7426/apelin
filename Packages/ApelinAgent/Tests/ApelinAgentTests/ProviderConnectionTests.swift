@testable import ApelinAgentWorker
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// A lock-protected fetch recorder: Swift Testing may run these tests concurrently.
private final class ConnectionFetchMock: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(status: Int, body: Data)]
    private var recorded: [URLRequest] = []

    init(_ responses: [(Int, String)]) {
        pending = responses.map { ($0.0, Data($0.1.utf8)) }
    }

    var requests: [URLRequest] {
        lock.withLock { recorded }
    }

    func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply = try lock.withLock { () throws -> (Int, Data) in
            recorded.append(request)
            guard !pending.isEmpty else { throw URLError(.badServerResponse) }
            return pending.removeFirst()
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.0, httpVersion: "HTTP/1.1", headerFields: nil) else {
            throw URLError(.badURL)
        }
        return (reply.1, response)
    }
}

@Suite("Provider connection probe and endpoint path regression")
struct ProviderConnectionTests {
    private static let endpoint = URL(string: "https://provider.example/v1/chat/completions")!
    private static let models = URL(string: "https://provider.example/v1/models")!
    private static let apiKey = "test-key-not-a-secret"

    private static func probe(
        model: String? = "user-model", format: String = "chat-completions",
        mock: ConnectionFetchMock,
    ) async -> AgentConnectionTestResponse {
        await ProviderConnectionTest.probe(
            endpoint: Self.endpoint, modelsEndpoint: Self.models, key: Self.apiKey,
            model: model, format: format, headers: nil, userAgent: nil,
            fetch: { request in try await mock.fetch(request) },
        )
    }

    private static func jsonBody(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test
    func `manual model skips model discovery`() async throws {
        let mock = ConnectionFetchMock([(200, #"data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}\n\n"#)])
        let result = await Self.probe(model: "chosen-by-user", mock: mock)
        let requests = mock.requests
        #expect(result.succeeded)
        #expect(result.model == "chosen-by-user")
        #expect(requests.count == 1)
        #expect(requests.first?.httpMethod == "POST")
        let request = try #require(requests.first)
        let body = try Self.jsonBody(request)
        #expect(body["model"] as? String == "chosen-by-user")
    }

    @Test
    func `automatic model uses discovered id rather than a fixed default`() async throws {
        let mock = ConnectionFetchMock([
            (200, #"{"data":[{"id":"tenant/custom-model"}]}"#),
            (200, #"data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}\n\n"#),
        ])
        let result = await Self.probe(model: nil, mock: mock)
        let requests = mock.requests
        #expect(result.succeeded)
        #expect(result.model == "tenant/custom-model")
        #expect(requests.map { $0.httpMethod ?? "" } == ["GET", "POST"])
        #expect(requests[0].url == Self.models)
        #expect(try Self.jsonBody(requests[1])["model"] as? String == "tenant/custom-model")
    }

    @Test
    func `empty model list does not post a completion`() async {
        let mock = ConnectionFetchMock([(200, #"{"data":[]}"#)])
        let result = await Self.probe(model: nil, mock: mock)
        #expect(!result.succeeded)
        #expect(mock.requests.map { $0.httpMethod ?? "" } == ["GET"])
    }

    @Test
    func `unauthorized model discovery does not post a completion`() async {
        let mock = ConnectionFetchMock([(401, #"{"error":"unauthorized"}"#)])
        let result = await Self.probe(model: nil, mock: mock)
        #expect(!result.succeeded)
        #expect(result.message?.localizedCaseInsensitiveContains("API key") == true)
        #expect(mock.requests.map { $0.httpMethod ?? "" } == ["GET"])
    }

    @Test
    func `responses format sends input and output token limit`() async throws {
        let mock = ConnectionFetchMock([(200, #"event: response.output_text.delta\ndata: {\"delta\":\"OK\"}\n\n"#)])
        let result = await Self.probe(format: "responses", mock: mock)
        let requests = mock.requests
        #expect(result.succeeded)
        #expect(requests.count == 1 && requests[0].httpMethod == "POST")
        let body = try Self.jsonBody(try #require(requests.first))
        #expect(body["model"] as? String == "user-model")
        #expect(body["input"] as? String == "Reply with OK.")
        #expect(body["max_output_tokens"] as? Int == 1)
        #expect(body["stream"] as? Bool == true)
        #expect(body["messages"] == nil && body["max_tokens"] == nil)
    }

    @Test
    func `chat completions format sends messages and token limit`() async throws {
        let mock = ConnectionFetchMock([(200, #"data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}\n\n"#)])
        let result = await Self.probe(mock: mock)
        let requests = mock.requests
        #expect(result.succeeded)
        #expect(requests.count == 1 && requests[0].httpMethod == "POST")
        let body = try Self.jsonBody(try #require(requests.first))
        #expect(body["model"] as? String == "user-model")
        #expect(body["max_tokens"] as? Int == 1)
        #expect(body["stream"] as? Bool == true)
        #expect(body["max_output_tokens"] == nil && body["input"] == nil)
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages == [["role": "user", "content": "Reply with OK."]])
    }

    @Test
    func `a responses-only endpoint is probed on the other route instead of failing`() async throws {
        let chat = URL(string: "https://provider.example/v1/chat/completions")!
        let responses = URL(string: "https://provider.example/v1/responses")!
        let mock = ConnectionFetchMock([
            (404, #"{"error":{"message":"this service only supports the Responses API"}}"#),
            (200, "event: response.output_text.delta\ndata: {\"delta\":\"OK\"}\n\n"),
        ])
        let result = await ProviderConnectionTest.probe(
            endpoint: chat, modelsEndpoint: Self.models, key: Self.apiKey,
            model: "user-model", format: "chat-completions", headers: nil, userAgent: nil,
            alternate: (format: "responses", endpoint: responses),
            fetch: { request in try await mock.fetch(request) },
        )
        #expect(result.succeeded)
        #expect(result.format == "responses")
        let requests = mock.requests
        #expect(requests.map { $0.url?.path ?? "" } == ["/v1/chat/completions", "/v1/responses"])
        #expect(try Self.jsonBody(requests[1])["input"] as? String == "Reply with OK.")
    }

    @Test
    func `a rejected key is not retried on the other route`() async {
        let mock = ConnectionFetchMock([(401, #"{"error":"unauthorized"}"#)])
        let result = await ProviderConnectionTest.probe(
            endpoint: Self.endpoint, modelsEndpoint: Self.models, key: Self.apiKey,
            model: "user-model", format: "chat-completions", headers: nil, userAgent: nil,
            alternate: (format: "responses", endpoint: URL(string: "https://provider.example/v1/responses")!),
            fetch: { request in try await mock.fetch(request) },
        )
        #expect(!result.succeeded)
        #expect(result.format == nil)
        #expect(mock.requests.count == 1)
    }

    @Test
    func `not found response does not claim route is certainly absent`() async {
        let mock = ConnectionFetchMock([(404, #"{"error":"not found"}"#)])
        let result = await Self.probe(mock: mock)
        #expect(!result.succeeded)
        let message = result.message?.lowercased() ?? ""
        #expect(!message.contains("route does not exist"))
        #expect(!message.contains("route is missing"))
        #expect(!message.contains("路由不存在"))
    }

    @Test(arguments: [
        ("https://provider.example", "chat-completions", "https://provider.example/v1/chat/completions"),
        ("https://provider.example/v1", "chat-completions", "https://provider.example/v1/chat/completions"),
        ("https://provider.example/custom/v1", "chat-completions", "https://provider.example/custom/v1/chat/completions"),
        ("https://provider.example/custom/v1/chat/completions", "chat-completions", "https://provider.example/custom/v1/chat/completions"),
        ("https://provider.example/custom/v1/responses", "responses", "https://provider.example/custom/v1/responses"),
    ])
    func `completion URL preserves base path and normalizes full endpoint`(baseURL: String, format: String, expected: String) throws {
        let endpoints = try #require(AccountDesk.connectionEndpoints(baseURL: baseURL, format: format))
        #expect(endpoints.completion.absoluteString == expected)
    }

    @Test(arguments: [
        "not a URL",
        "ftp://provider.example/v1",
        "https:///v1",
        "https://user@provider.example/v1",
        "https://provider.example/v1?token=x",
        "https://provider.example/v1#fragment",
    ])
    func `rejects invalid or unsafe endpoint URLs`(baseURL: String) {
        #expect(AccountDesk.connectionEndpoints(baseURL: baseURL, format: "chat-completions") == nil)
    }
}
