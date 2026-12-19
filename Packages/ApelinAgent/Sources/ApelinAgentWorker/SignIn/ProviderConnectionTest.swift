import ApelinProtocol
import Foundation
import KWWKAI

/// One real round trip against a configured endpoint. The probe sends a tiny
/// streaming completion request and only reports a local verdict, never the body.
enum ProviderConnectionTest {
    /// A format the endpoint refused as a whole, so the other one can be tried.
    private struct Refusal {
        var status: Int
    }

    static func probe(
        endpoint: URL, modelsEndpoint: URL, key: String, model: String?, format: String,
        headers raw: String?, userAgent: String?,
        alternate: (format: String, endpoint: URL)? = nil,
        fetch: ProviderBalance.Fetch = ProviderBalance.fetch,
    ) async -> AgentConnectionTestResponse {
        guard !key.isEmpty, key.count <= 4096, !key.contains("\r"), !key.contains("\n") else {
            return AgentConnectionTestResponse(succeeded: false, message: "Enter a valid API key without spaces or line breaks.")
        }

        var selectedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if selectedModel.isEmpty {
            let discovery = await discoverModel(
                endpoint: modelsEndpoint, key: key, headers: raw, userAgent: userAgent, fetch: fetch,
            )
            guard let discovered = discovery.model else {
                return discovery.failure ?? AgentConnectionTestResponse(
                    succeeded: false, message: String(localized: "Enter the model ID accepted by this provider."),
                )
            }
            selectedModel = discovered
        }

        var result = await self.probeFormat(
            endpoint: endpoint, key: key, model: selectedModel, format: format,
            headers: raw, userAgent: userAgent, fetch: fetch,
        )
        // Some endpoints serve only one of the two OpenAI routes. Ask the other one
        // before blaming the key or the model, and report the format that answered.
        if result.verdict == .wrongRoute, let alternate {
            let second = await self.probeFormat(
                endpoint: alternate.endpoint, key: key, model: selectedModel, format: alternate.format,
                headers: raw, userAgent: userAgent, fetch: fetch,
            )
            if second.verdict == .answered {
                result = second
                result.response.format = alternate.format
            }
        }
        return result.response
    }

    private enum Verdict { case answered, wrongRoute, rejected }

    private struct Attempt {
        var verdict: Verdict
        var response: AgentConnectionTestResponse
    }

    private static func probeFormat(
        endpoint: URL, key: String, model: String, format: String,
        headers raw: String?, userAgent: String?, fetch: ProviderBalance.Fetch,
    ) async -> Attempt {
        // Streaming is the only mode some endpoints accept, and a one-token stream
        // is no more expensive than a one-token completion.
        let body: [String: Any] = format == "responses"
            ? ["model": model, "input": "Reply with OK.", "max_output_tokens": 1, "stream": true]
            : ["model": model, "messages": [["role": "user", "content": "Reply with OK."]], "max_tokens": 1, "stream": true]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            return Attempt(verdict: .rejected, response: AgentConnectionTestResponse(succeeded: false, message: "Unable to build the test request."))
        }
        var request = makeRequest(endpoint, method: "POST", key: key, headers: raw, userAgent: userAgent)
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await fetch(request)
            guard response.url == request.url else {
                return Attempt(verdict: .rejected, response: AgentConnectionTestResponse(succeeded: false, message: "The endpoint answered from a different address. Check the base URL."))
            }
            let text = String(decoding: data.prefix(64 * 1024), as: UTF8.self)
            switch response.statusCode {
            case 200:
                let recognized = format == "responses"
                    ? text.contains("\"output\"") || text.contains("response.") || text.contains("output_text")
                    : text.contains("chat.completion") || text.contains("\"choices\"") || text.contains("\"delta\"")
                guard recognized else {
                    return Attempt(verdict: .rejected, response: AgentConnectionTestResponse(
                        succeeded: false, message: "The endpoint answered, but not with a completion. Check the API format.",
                    ))
                }
                return Attempt(verdict: .answered, response: AgentConnectionTestResponse(succeeded: true, model: model, format: format))
            case 404:
                return Attempt(verdict: .wrongRoute, response: AgentConnectionTestResponse(
                    succeeded: false,
                    message: String(localized: "The endpoint could not find the selected model or API route. Check the model ID, base URL and API format."),
                    model: model,
                ))
            case 400, 422:
                // A route that exists but refuses the body is still the wrong shape: offer the other format.
                let wrongShape = text.contains("completions") || text.contains("Responses") || text.contains("responses")
                    || text.contains("stream") || text.contains("unsupported")
                return Attempt(verdict: wrongShape ? .wrongRoute : .rejected, response: AgentConnectionTestResponse(
                    succeeded: false,
                    message: "The endpoint rejected the test request. Check the model ID and API format.",
                    model: model,
                ))
            case 401, 403:
                return Attempt(verdict: .rejected, response: AgentConnectionTestResponse(succeeded: false, message: "The endpoint rejected this API key."))
            case 429:
                return Attempt(verdict: .rejected, response: AgentConnectionTestResponse(succeeded: false, message: "The endpoint is rate limiting requests right now."))
            default:
                return Attempt(verdict: .rejected, response: AgentConnectionTestResponse(succeeded: false, message: "The endpoint answered with an error."))
            }
        } catch let error as URLError where error.code == .timedOut {
            return Attempt(verdict: .rejected, response: AgentConnectionTestResponse(succeeded: false, message: "The endpoint did not answer in time."))
        } catch {
            return Attempt(verdict: .rejected, response: AgentConnectionTestResponse(succeeded: false, message: "The endpoint could not be reached."))
        }
    }

    private static func discoverModel(
        endpoint: URL, key: String, headers: String?, userAgent: String?, fetch: ProviderBalance.Fetch,
    ) async -> (model: String?, failure: AgentConnectionTestResponse?) {
        let request = makeRequest(endpoint, method: "GET", key: key, headers: headers, userAgent: userAgent)
        do {
            let (data, response) = try await fetch(request)
            guard response.url == request.url else {
                return (nil, AgentConnectionTestResponse(succeeded: false, message: "The endpoint answered from a different address. Check the base URL."))
            }
            guard response.statusCode == 200, data.count <= 4 * 1024 * 1024,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let message: String
                switch response.statusCode {
                case 401, 403: message = "The endpoint rejected this API key."
                case 404: message = String(localized: "This base URL has no model list endpoint. Enter the model ID manually.")
                case 429: message = "The endpoint is rate limiting requests right now."
                default: message = String(localized: "Enter the model ID accepted by this provider.")
                }
                return (nil, AgentConnectionTestResponse(succeeded: false, message: message))
            }
            let entries = (root["data"] as? [[String: Any]])
                ?? (root["models"] as? [[String: Any]])
                ?? (root["items"] as? [[String: Any]])
                ?? []
            let model = entries.compactMap { ($0["id"] ?? $0["name"]) as? String }
                .first { !$0.isEmpty && $0.count <= 256 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }
            guard let model else {
                return (nil, AgentConnectionTestResponse(succeeded: false, message: String(localized: "Enter the model ID accepted by this provider.")))
            }
            return (model, nil)
        } catch let error as URLError where error.code == .timedOut {
            return (nil, AgentConnectionTestResponse(succeeded: false, message: "The endpoint did not answer in time."))
        } catch {
            return (nil, AgentConnectionTestResponse(succeeded: false, message: "The endpoint could not be reached."))
        }
    }

    private static func makeRequest(_ endpoint: URL, method: String, key: String, headers raw: String?, userAgent: String?) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let userAgent, !userAgent.isEmpty, !userAgent.contains("\r"), !userAgent.contains("\n") {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let raw, let data = raw.data(using: .utf8),
           let custom = try? JSONDecoder().decode([String: String].self, from: data) {
            for (name, value) in custom.prefix(64) where !name.isEmpty && !value.contains("\r") && !value.contains("\n") {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        return request
    }
}